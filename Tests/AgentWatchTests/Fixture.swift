import Foundation
import SQLite3
@testable import AgentWatchCore

/// Test-only writer. It cannot point at a supplied path or the user's Codex home.
final class Fixture {
    enum Source: String, CaseIterable {
        case state = "state_5"
        case history = "thread_history_1"
        case board = "agent_message_board_1"
    }

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agent-watch-fixture-" + UUID().uuidString, isDirectory: true)
    var location: CodexLocation { CodexLocation(directory: directory) }
    private var writers: [Source: OpaquePointer] = [:]
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let time: Int64 = 1_790_000_000

    init(sources: [Source] = Source.allCases) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for source in sources {
            let file = directory.appendingPathComponent(source.rawValue + ".sqlite")
            var db: OpaquePointer?
            guard sqlite3_open(file.path, &db) == SQLITE_OK, let db else { throw FixtureError("Can't open test fixture") }
            writers[source] = db
            try exec(source, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
            // Darwin can keep WAL sidecars by default. Explicitly create the
            // closed, sidecar-free case when the last fixture writer exits.
            var persist: Int32 = 0
            sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
        }
        if sources.contains(.state) {
            try exec(.state, """
            CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT NOT NULL);
            CREATE TABLE project_roots(project_id TEXT NOT NULL, position INTEGER, path TEXT);
            CREATE TABLE threads(
              id TEXT PRIMARY KEY, cwd TEXT NOT NULL, project_id TEXT, name TEXT, title TEXT DEFAULT '',
              source TEXT DEFAULT 'vscode', thread_source TEXT DEFAULT 'user', archived INTEGER DEFAULT 0,
              created_at INTEGER DEFAULT 1789999200, updated_at INTEGER DEFAULT 1790000000,
              rollout_path TEXT DEFAULT '', agent_path TEXT, agent_nickname TEXT, agent_role TEXT,
              attached_thread_parent_id TEXT
            );
            CREATE TABLE thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT PRIMARY KEY,status TEXT DEFAULT 'open');
            INSERT INTO projects VALUES ('store','Storefront'),('other','Other');
            INSERT INTO project_roots VALUES ('store',0,'/code/store'),('other',0,'/code/store-other'),
                                               ('store',1,'/code/shared'),('other',1,'/code/store');
            """)
        }
        if sources.contains(.history) {
            try exec(.history, """
            CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,rollout_ordinal INTEGER,status TEXT,started_at INTEGER,completed_at INTEGER);
            CREATE INDEX ti ON thread_turns(thread_id,rollout_ordinal);
            CREATE TABLE thread_items(thread_id TEXT, item_id TEXT, rollout_ordinal INTEGER, created_at_ms INTEGER,
              item_type TEXT, item_json TEXT, updated_at_ordinal INTEGER DEFAULT 0, completed_at_ms INTEGER);
            CREATE UNIQUE INDEX ip ON thread_items(thread_id,rollout_ordinal);
            CREATE INDEX iu ON thread_items(thread_id,updated_at_ordinal);
            """)
        }
        if sources.contains(.board) {
            try exec(.board, """
            CREATE TABLE posts(seq INTEGER PRIMARY KEY AUTOINCREMENT,board TEXT,id TEXT,channel TEXT,root TEXT,
                               author TEXT,timestamp INTEGER,payload TEXT,request_id TEXT,request TEXT);
            CREATE TABLE deleted_boards(board TEXT PRIMARY KEY);
            """)
        }
    }

    func close(_ source: Source) {
        if let db = writers.removeValue(forKey: source) { sqlite3_close(db) }
    }

    /// Simulate a changing database without racing a writer or opening a real Codex file.
    func markChanging(_ source: Source) throws -> URL {
        let journal = directory.appendingPathComponent(source.rawValue + ".sqlite-journal")
        try Data().write(to: journal, options: .withoutOverwriting)
        return journal
    }

    // SQLite shares an already mapped WAL index between all connections in
    // one process. A same-process fixture writer would give the reader a
    // writable -shm mapping that the real app, a separate process, never has.
    // Use the system SQLite CLI as an independent writer *only to this fixture*.
    @MainActor func withLiveWriter(_ body: @MainActor () async throws -> Void) async throws {
        close(.state)
        close(.history)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-init", "/dev/null", "-batch", "-bail", ":memory:"]
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        let setup = """
            ATTACH DATABASE 'state_5.sqlite' AS catalog;
            ATTACH DATABASE 'thread_history_1.sqlite' AS history;
            UPDATE catalog.threads SET name='From the WAL';
            UPDATE history.thread_turns SET status='waitingOnUserInput';
            SELECT 'ready';

            """
        try input.fileHandleForWriting.write(contentsOf: Data(setup.utf8))
        let status = output.fileHandleForReading.availableData
        guard String(decoding: status, as: UTF8.self).contains("ready") else {
            throw FixtureError("The test WAL writer could not start.")
        }
        try await body()
    }

    deinit {
        for db in writers.values { sqlite3_close(db) }
        try? FileManager.default.removeItem(at: directory)
    }

    private struct FixtureError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    func exec(_ source: Source, _ sql: String) throws {
        guard let db = writers[source] else { throw FixtureError("Test writer already closed") }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw FixtureError(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func literal(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
    }

    func add(_ id: String, title: String = "", parent: String? = nil, path: String? = nil,
             cwd: String = "/code/store", rollout: String = "") throws {
        let kind = parent == nil ? "user" : "subagent"
        let source = parent == nil ? "vscode" : #"{"subagent":{"thread_spawn":{}}}"#
        try exec(.state, """
        INSERT INTO threads (id,cwd,name,agent_path,source,thread_source,rollout_path) VALUES
          (\(literal(id)),\(literal(cwd)),\(literal(title)),\(path.map(literal) ?? "NULL"),\(literal(source)),\(literal(kind)),\(literal(rollout)));
        """)
        if let parent {
            try exec(.state, "INSERT INTO thread_spawn_edges VALUES (\(literal(parent)),\(literal(id)),'open')")
        }
    }

    func turn(_ id: String, status: String = "inProgress", ordinal: Int = 1, age: Int64 = 30) throws {
        let end = status == "inProgress" ? "NULL" : String(Self.time - age + 5)
        try exec(.history, """
        INSERT INTO thread_turns VALUES (\(literal(id)),'t\(ordinal)',\(ordinal),\(literal(status)),\(Self.time-age),\(end));
        """)
    }

    func item(_ id: String, _ ordinal: Int, _ type: String, _ fields: [String: Any], age: Int64 = 1) throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        try exec(.history, """
        INSERT INTO thread_items(thread_id,item_id,rollout_ordinal,created_at_ms,item_type,item_json,updated_at_ordinal)
        VALUES (\(literal(id)),'i\(ordinal)',\(ordinal),\((Self.time-age)*1000),\(literal(type)),\(literal(json)),\(ordinal))
        """)
    }

    func post(_ id: String, task: String, author: String, sender: String, targets: [String] = [],
              topic: String? = nil, text: String, age: Int64 = 0) throws {
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: ["text": text]), as: UTF8.self)
        let request = String(decoding: try JSONSerialization.data(withJSONObject: ["agents_to_notify": targets]), as: UTF8.self)
        try exec(.board, """
            INSERT INTO posts(board,id,channel,root,author,timestamp,payload,request_id,request)
            VALUES (\(literal(task)),\(literal(id)),'team',\(literal(topic ?? id)),\(literal(author)),
                    \((Self.time-age)*1_000_000),\(literal(payload)),\(literal(sender + ":call")),\(literal(request)));
            """)
    }

    func snapshotFiles() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            result[file.lastPathComponent] = try Data(contentsOf: file)
        }
        return result
    }
}
