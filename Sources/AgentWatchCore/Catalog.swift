import Foundation

package struct CodexLocation: Sendable {
    let directory: URL

    package init(directory: URL) {
        self.directory = directory.standardizedFileURL.resolvingSymlinksInPath()
    }

    package static func current(environment env: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        func expanded(_ text: String?) -> URL? {
            guard let text = text?.trimmed, !text.isEmpty else { return nil }
            let path = (text as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        if let override = expanded(env["CODEX_SQLITE_HOME"]) { return Self(directory: override) }
        let codex = expanded(env["CODEX_HOME"]) ?? home.appendingPathComponent(".codex")
        // Only a top-level sqlite_home matters. Never read auth.json or start Codex.
        if let config = try? String(contentsOf: codex.appendingPathComponent("config.toml"), encoding: .utf8) {
            for raw in config.components(separatedBy: .newlines) {
                let line = raw.trimmed
                if line.hasPrefix("[") { break }
                let parts = line.split(separator: "=", maxSplits: 1).map { String($0).trimmed }
                guard parts.count == 2, parts[0] == "sqlite_home", let quote = parts[1].first,
                      quote == "\"" || quote == "'", let end = parts[1].dropFirst().firstIndex(of: quote),
                      let folder = expanded(String(parts[1][parts[1].index(after: parts[1].startIndex)..<end])) else { continue }
                return Self(directory: folder)
            }
        }
        return Self(directory: codex)
    }

    enum Source: String {
        case state
        case history = "thread_history"
        case board = "agent_message_board"

        var version: Int { self == .state ? 5 : 1 }
        var filename: String { "\(rawValue)_\(version).sqlite" }
    }

    var state: URL { directory.appendingPathComponent(Source.state.filename) }
    var history: URL { directory.appendingPathComponent(Source.history.filename) }
    var board: URL { directory.appendingPathComponent(Source.board.filename) }

    /// After a migration the old database may still be present and unchanged.
    /// Check names before any cache hit, without opening an unknown database.
    func newerDatabases() throws -> [Source: String] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            throw ReadFailure.missing
        }
        var newest: [Source: (version: Int, name: String)] = [:]
        for name in names where name.hasSuffix(".sqlite") {
            let stem = name.dropLast(".sqlite".count)
            guard let separator = stem.lastIndex(of: "_"),
                  let source = Source(rawValue: String(stem[..<separator])) else { continue }
            let number = stem[stem.index(after: separator)...]
            guard number.allSatisfy({ $0.isASCII && $0.isNumber }), let version = Int(number),
                  version > (newest[source]?.version ?? source.version),
                  FileStamp(directory.appendingPathComponent(name)) != nil else { continue }
            newest[source] = (version, name)
        }
        return newest.mapValues(\.name)
    }
}

struct ThreadInfo: Sendable {
    let id: String
    let parentID: String?
    let path: String
    let nickname: String?
    let role: String?
    let historyID: String
    let title: TaskTitle
    let updated: Date
    let created: Date
    var depth: Int = 0

    var person: Participant {
        let raw = path.split(separator: "/").last.map(String.init) ?? ""
        let name = parentID == nil ? "Lead" : Self.displayName(raw.nonEmpty ?? nickname ?? role ?? "Agent")
        return Participant(id: id, name: name, path: path)
    }

    static func displayName(_ raw: String) -> String {
        raw.split(whereSeparator: { $0 == "_" || $0 == "-" }).map { part in
            switch part.lowercased() {
            case "qa", "api", "ui", "ux", "sql", "db", "pdf", "cli", "css", "html": return part.uppercased()
            default: return part.prefix(1).uppercased() + part.dropFirst()
            }
        }.joined(separator: " ")
    }

    // When a rollout is rotated, the registry keeps its root thread ID, but
    // thread_history uses the UUID after the underscore for the new projection.
    static func projectionID(threadID: String, rolloutPath: String) -> String {
        guard let file = rolloutPath.split(separator: "/").last,
              let separator = file.lastIndex(of: "_"), file[..<separator].hasSuffix(threadID),
              let suffix = file[file.index(after: separator)...].split(separator: ".").first,
              UUID(uuidString: String(suffix)) != nil else { return threadID }
        return String(suffix)
    }
}

struct TaskTree: Sendable {
    let projectID: String
    let root: ThreadInfo
    let members: [ThreadInfo]
    var id: String { root.id }
    var latest: Date { members.map(\.updated).max() ?? root.updated }
}

struct Catalog {
    private struct Entry {
        let thread: ThreadInfo
        let projectID: String?
        let cwd: String
        let primary: Bool
        let eligible: Bool
    }

    let projects: [Project]
    let trees: [TaskTree]
    let defaultProject: String?
    let redactsTaskTitles: Bool

    init(database db: ReadOnlyDatabase, redactTaskTitles: Bool = true) throws {
        redactsTaskTitles = redactTaskTitles
        let columns = try db.columns("threads")
        guard Set(["id", "cwd", "archived", "source", "rollout_path", "updated_at", "created_at"]).isSubset(of: columns) else {
            throw ReadFailure.incompatible
        }
        // Every dynamic identifier is a literal from this compile-time list.
        func field(_ column: String, fallback: String = "NULL") -> String {
            columns.contains(column) ? "t.\(column)" : fallback
        }
        var known: [String: Project] = [:]
        var routes: [(projectID: String, position: Int64, path: String)] = []
        if try db.columns("projects").isSuperset(of: ["id", "name"]) {
            // Explicit ownership doesn't depend on the optional folder index.
            var folders: [String: [String]] = [:]
            if try db.columns("project_roots").isSuperset(of: ["project_id", "path", "position"]) {
                try db.query("""
                    SELECT r.project_id,r.path,r.position FROM project_roots r
                    JOIN projects p ON p.id=r.project_id ORDER BY r.position,r.project_id
                    """) { row in
                    guard let path = row.value(1)?.nonEmpty else { return }
                    let normalized = Self.normalized(path)
                    folders[row.text(0), default: []].append(normalized)
                    routes.append((row.text(0), row.number(2), normalized))
                }
            }
            try db.query("SELECT id,name FROM projects") { row in
                let key = row.text(0)
                let name = DisplayText.safe(row.text(1))
                known[key] = Project(id: key, name: name, folders: folders[key] ?? [])
            }
        }
        // Most specific path wins. A primary root takes precedence over a
        // secondary working folder shared across several Codex projects.
        routes.sort {
            if $0.path.count != $1.path.count { return $0.path.count > $1.path.count }
            if $0.position != $1.position { return $0.position < $1.position }
            return $0.projectID < $1.projectID
        }
        let rootTables = try db.columns("thread_spawn_edges")
        guard rootTables.isSuperset(of: ["child_thread_id", "parent_thread_id"]) else {
            throw ReadFailure.incompatible
        }

        let source = field("thread_source")
        let owner = field("attached_thread_parent_id")
        let updated = "COALESCE(\(field("updated_at_ms")),t.updated_at*1000)"
        let created = "COALESCE(\(field("created_at_ms")),t.created_at*1000)"
        var entries: [String: Entry] = [:]
        var children: [String: [String]] = [:]
        // Include spawned descendants even if they have no preview, a different
        // cwd, or no project ID. Skip internal reviewer/compaction sessions.
        try db.query("""
            SELECT t.id, e.parent_thread_id, \(field("agent_path")), \(field("agent_nickname")),
                   \(field("agent_role")), t.rollout_path,
                   CASE WHEN e.child_thread_id IS NULL THEN \(field("name")) END,
                   CASE WHEN e.child_thread_id IS NULL THEN \(field("title")) END,
                   \(updated), \(created), \(field("project_id")),
                   t.cwd, t.source, \(source), \(owner)
            FROM threads t
            LEFT JOIN thread_spawn_edges e ON t.id=e.child_thread_id
            WHERE t.archived=0 AND
              (e.child_thread_id IS NOT NULL OR
               (\(owner) IS NULL AND t.source IN ('vscode','cli','exec','{"custom":"chatgpt"}','{"custom":"atlas"}')
                AND COALESCE(\(source),'') NOT IN ('subagent','guardian_review','security_scan')
                AND (t.source!='exec' OR \(source)='user' OR EXISTS
                     (SELECT 1 FROM thread_spawn_edges s WHERE s.parent_thread_id=t.id))))
            """) { row in
            let id = row.text(0)
            let parent = row.value(1)
            let path = row.value(2)?.nonEmpty.map(DisplayText.safe) ?? (parent == nil ? "/root" : "")
            let info = ThreadInfo(
                id: id, parentID: parent, path: path,
                nickname: row.value(3)?.nonEmpty.map(DisplayText.safe), role: row.value(4)?.nonEmpty.map(DisplayText.safe),
                historyID: ThreadInfo.projectionID(threadID: id, rolloutPath: row.text(5)),
                title: Summary.title(name: row.text(6), fallback: row.text(7), redact: redactTaskTitles),
                updated: Date(milliseconds: row.number(8)), created: Date(milliseconds: row.number(9))
            )
            if let parent { children[parent, default: []].append(id) }
            entries[id] = Entry(thread: info, projectID: row.value(10), cwd: Self.normalized(row.text(11)),
                                primary: parent == nil, eligible: row.present(6) || !row.text(7).isEmpty || row.text(13) == "user")
        }

        // An archived intermediary can still have unarchived children. Use
        // only its edges, never its title, history, or status. An archived
        // root cannot start a tree and disconnected subagents stay hidden.
        if children.keys.contains(where: { entries[$0] == nil }) {
            try db.query("""
                SELECT e.parent_thread_id, e.child_thread_id
                FROM thread_spawn_edges e JOIN threads t ON t.id=e.child_thread_id
                WHERE t.archived=1
                """) { row in
                children[row.text(0), default: []].append(row.text(1))
            }
        }

        var trees: [TaskTree] = []
        for entry in entries.values where entry.primary {
            let root = entry.thread
            var members = [root]
            var seen = Set([root.id])
            var queue = [(id: root.id, depth: 0)]
            var next = 0
            while next < queue.count {
                let parent = queue[next]
                next += 1
                for id in (children[parent.id] ?? []).sorted() where seen.insert(id).inserted {
                    let depth = parent.depth + 1
                    queue.append((id, depth))
                    guard var child = entries[id]?.thread else { continue }
                    child.depth = depth
                    members.append(child)
                }
            }
            guard entry.eligible || members.count > 1 else { continue }
            let matched = routes.first { entry.cwd == $0.path || entry.cwd.hasPrefix($0.path + "/") }
            let projectID: String
            if let explicit = entry.projectID?.nonEmpty {
                // A missing owner is not permission to attach this conversation
                // to another project that happens to share its working folder.
                guard known[explicit] != nil else { continue }
                projectID = explicit
            } else if let matched {
                projectID = matched.projectID
            } else {
                projectID = "folder:" + entry.cwd
                let label = entry.cwd.split(separator: "/").last.map(String.init) ?? "Other sessions"
                known[projectID] = known[projectID] ?? Project(id: projectID, name: label, folders: [entry.cwd])
            }
            let tree = TaskTree(projectID: projectID, root: root, members: members)
            known[projectID]?.taskCount += 1
            let last = known[projectID]?.lastActivity ?? 0
            known[projectID]?.lastActivity = max(last, Int64(tree.latest.timeIntervalSince1970 * 1000))
            trees.append(tree)
        }
        self.trees = trees.sorted { $0.latest != $1.latest ? $0.latest > $1.latest : $0.id < $1.id }
        projects = known.values.sorted {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity :
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        // Start on a useful team, not on e.g. the most recent housekeeping thread.
        defaultProject = self.trees.first { $0.members.count > 1 }?.projectID ?? projects.first?.id
    }

    private static func normalized(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        return (path as NSString).standardizingPath
    }
}
