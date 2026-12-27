import Foundation
import SQLite3

/// Identity + nanosecond timestamps. Codex can replace a database, not just append to its WAL.
struct FileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: time_t
    let nanoseconds: Int

    init?(_ file: URL) {
        var info = stat()
        guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    func sameFile(as other: Self) -> Bool { device == other.device && inode == other.inode }
}

struct DatabaseStamp: Equatable, Sendable {
    let main: FileStamp?
    let wal: FileStamp?
    let hasSHM: Bool
    let hasJournal: Bool

    init(_ url: URL) {
        main = FileStamp(url)
        wal = FileStamp(URL(fileURLWithPath: url.path + "-wal"))
        hasSHM = FileManager.default.fileExists(atPath: url.path + "-shm")
        hasJournal = FileManager.default.fileExists(atPath: url.path + "-journal")
    }
}

enum ReadFailure: Error, Equatable {
    case missing
    case changing
    case incompatible
    case newerVersion(String)
    case notReadOnly
    case sqlite(Int32)

    var isTransient: Bool {
        switch self {
        case .changing: true
        case .sqlite(let code): [SQLITE_BUSY, SQLITE_LOCKED].contains(code & 0xff)
        default: false
        }
    }
}

/// One short-lived handle per source and refresh, confined to the reader actor.
/// No writable connection, ATTACH, schema creation or checkpoint. Never retain a read
/// transaction across UI work or sleeps.
final class ReadOnlyDatabase {
    private let db: OpaquePointer
    private let url: URL
    let stamp: DatabaseStamp
    private var statements: [String: OpaquePointer] = [:]

    init(_ url: URL) throws {
        self.url = url
        stamp = DatabaseStamp(url)
        guard stamp.main != nil else { throw ReadFailure.missing }
        // Even a read-only open can create a missing -shm on a WAL database. A
        // closed database with no journals is read as one guarded, disposable
        // snapshot. Never use immutable on a live WAL or keep it between reads.
        guard !stamp.hasJournal, (stamp.wal != nil) == stamp.hasSHM else {
            throw ReadFailure.changing
        }
        let options = stamp.wal == nil ? "immutable=1" : "readonly_shm=1"
        // Foundation deliberately abbreviates /private/var to /var on macOS.
        // Resolve the parent at the POSIX layer so NOFOLLOW also works in a
        // custom home under /var or /tmp. Do not follow the file itself.
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { throw ReadFailure.missing }
        defer { free(parent) }
        let physical = URL(fileURLWithPath: String(cString: parent), isDirectory: true).appendingPathComponent(url.lastPathComponent)
        let uri = physical.absoluteString + "?mode=ro&" + options
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW
        let rc = sqlite3_open_v2(uri, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw ReadFailure.sqlite(rc)
        }
        guard sqlite3_db_readonly(handle, "main") == 1 else {
            sqlite3_close_v2(handle)
            throw ReadFailure.notReadOnly
        }
        db = handle
        sqlite3_busy_timeout(db, 80)
        // Pin a coherent read snapshot for this refresh only. A writer may
        // append several history items between our index and message queries.
        let result = sqlite3_exec(db, """
            PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY;
            BEGIN DEFERRED;
            """, nil, nil, nil)
        guard result == SQLITE_OK else { throw ReadFailure.sqlite(result) }
    }

    /// Discard a cold read if Codex began writing, or if its file was replaced.
    func validate() throws {
        let current = DatabaseStamp(url)
        guard let a = stamp.main, let b = current.main, a.sameFile(as: b),
              stamp.wal != nil || current == stamp else { throw ReadFailure.changing }
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(db)
    }

    func requireTable(_ name: String, columns: Set<String>) throws {
        let available = try self.columns(name)
        guard columns.isSubset(of: available) else { throw ReadFailure.incompatible }
    }

    func columns(_ table: String) throws -> Set<String> {
        var names = Set<String>()
        try query("SELECT name FROM pragma_table_info(?)", [.text(table)]) {
            names.insert($0.text(0))
        }
        return names
    }

    enum Parameter {
        case text(String)
        case number(Int64)
    }

    struct Row {
        fileprivate let statement: OpaquePointer
        func value(_ column: Int32) -> String? {
            guard let ptr = sqlite3_column_text(statement, column) else { return nil }
            let size = Int(sqlite3_column_bytes(statement, column))
            return String(decoding: UnsafeBufferPointer(start: ptr, count: size), as: UTF8.self)
        }
        func text(_ column: Int32) -> String { value(column) ?? "" }
        func number(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func present(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) != SQLITE_NULL }
    }

    func query(_ sql: String, _ params: [Parameter] = [], row: (Row) throws -> Void) throws {
        let statement: OpaquePointer
        if let cached = statements[sql] {
            statement = cached
        } else {
            var pointer: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &pointer, nil)
            guard rc == SQLITE_OK, let pointer else { throw ReadFailure.sqlite(rc) }
            guard sqlite3_stmt_readonly(pointer) == 1 else {
                sqlite3_finalize(pointer)
                throw ReadFailure.notReadOnly
            }
            statements[sql] = pointer
            statement = pointer
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        guard Int(sqlite3_bind_parameter_count(statement)) == params.count else { throw ReadFailure.incompatible }
        for (index, item) in params.enumerated() {
            let rc: Int32
            switch item {
            case .text(let text):
                rc = sqlite3_bind_text(statement, Int32(index + 1), text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .number(let value):
                rc = sqlite3_bind_int64(statement, Int32(index + 1), value)
            }
            guard rc == SQLITE_OK else { throw ReadFailure.sqlite(rc) }
        }
        while true {
            let rc = sqlite3_step(statement)
            switch rc {
            case SQLITE_ROW: try row(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw ReadFailure.sqlite(rc)
            }
        }
    }
}
