import Foundation

package struct SourceError: LocalizedError, Sendable {
    package let message: String
    package var errorDescription: String? { message }

    init(_ source: String, _ error: any Error) {
        switch error as? ReadFailure {
        case .missing: message = "\(source) not found."
        case .changing: message = "\(source) is changing. Retrying…"
        case .incompatible: message = "\(source) has an unsupported schema."
        case .newerVersion(let filename): message = "\(source) uses an unsupported version (\(filename)). Update Agent Watch."
        case .notReadOnly: message = "Couldn’t open \(source) read-only."
        case .sqlite(let code): message = "Can’t read \(source) (SQLite \(code))."
        default: message = "\(source) unavailable."
        }
    }
}

/// A pull-only reader. Everything including summaries is held in memory and
/// scoped to the currently selected project. No process, sockets or credentials.
package actor CodexReader {
    private let location: CodexLocation
    private var catalog: Catalog?
    private var history: [String: ThreadHistory] = [:]
    private var posts: [String: [BoardPost]] = [:]
    private var last: WatchSnapshot?
    private var lastStamps: [DatabaseStamp] = []
    private var lastPages: [String: Int] = [:]
    private var lastCheck: Date = .distantPast
    private var indexFailureSince: Date?
    private var historyFailureSince: Date?
    private var boardFailureSince: Date?

    package init(location: CodexLocation = .current()) {
        self.location = location
    }

    package func snapshot(projectID: String?, pages: [String: Int] = [:], now: Date = .now,
                          force: Bool = false, redactTaskTitles: Bool = true) throws -> WatchSnapshot {
        let newer: [CodexLocation.Source: String]
        do {
            newer = try location.newerDatabases()
        } catch {
            // Without a directory listing we can't rule out an index migration.
            catalog = nil
            last = nil
            history = [:]
            posts = [:]
            throw SourceError("Codex thread index", error)
        }
        let stamps = [location.state, location.history, location.board].map(DatabaseStamp.init)
        let previousStamps = lastStamps
        func changed(_ index: Int) -> Bool {
            force || previousStamps.isEmpty || stamps[index] != previousStamps[index]
        }
        func replaced(_ index: Int) -> Bool {
            guard !previousStamps.isEmpty, let a = stamps[index].main,
                  let b = previousStamps[index].main else { return true }
            return !a.sameFile(as: b)
        }
        var catalog = self.catalog
        // Re-read titles even when Codex is idle. This isn't a project change:
        // retain the history window, including rows held open in the inspector.
        let stateChanged = newer[.state] != nil || changed(0) || indexFailureSince != nil
            || catalog?.redactsTaskTitles != redactTaskTitles
        if stateChanged {
            do {
                if let file = newer[.state] { throw ReadFailure.newerVersion(file) }
                let db = try ReadOnlyDatabase(location.state)
                let result = try Catalog(database: db, redactTaskTitles: redactTaskTitles)
                try db.validate()
                catalog = result
            } catch {
                let failure = SourceError("Codex thread index", error)
                let since = indexFailureSince ?? now
                indexFailureSince = since
                // No fresh index means no verified team membership. During
                // a brief lock only, display the *previous* team's messages
                // with unknown status. Never mix them with newly read data.
                if newer.isEmpty, let catalog, let last, let selected = last.projectID, last.project != nil,
                   selected == (projectID ?? catalog.defaultProject),
                   (error as? ReadFailure)?.isTransient == true,
                   [since, historyFailureSince, boardFailureSince].compactMap({ $0 }).allSatisfy({
                       (0..<30).contains(now.timeIntervalSince($0))
                   }), sameSources(as: previousStamps) {
                    let trees = catalog.trees.filter { $0.projectID == selected }
                    let tasks = try makeTasks(trees, history: history, posts: posts, now: now, historyIsCurrent: false)
                    var fallback = WatchSnapshot(projects: catalog.projects, projectID: selected, tasks: tasks,
                                                 notices: [], indexError: failure.message,
                                                 historyIsCurrent: false, boardIsCurrent: false)
                    // The cached catalog may predate re-enabling protection.
                    if redactTaskTitles { fallback.maskTaskTitles() }
                    return fallback
                }
                self.catalog = nil
                last = nil
                history = [:]
                posts = [:]
                throw failure
            }
        }
        guard let catalog else { throw SourceError("Codex thread index", ReadFailure.missing) }
        // Only a first launch without a selection may choose a default. Keep a
        // missing ID so polling can recover it and preferences never drift.
        let selected = projectID ?? catalog.defaultProject
        let projectChanged = last == nil || last?.projectID != selected
        let historyChanged = newer[.history] != nil || changed(1) || stateChanged || projectChanged
            || lastPages != pages || historyFailureSince != nil
        let boardFileChanged = newer[.board] != nil || changed(2) || boardFailureSince != nil
        if let last, !historyChanged, !boardFileChanged, now.timeIntervalSince(lastCheck) < 10 {
            return last
        }
        let trees = catalog.trees.filter { $0.projectID == selected }
        let reset = projectChanged || trees.isEmpty || replaced(0)
        // Stage the whole refresh. A cancelled project switch must not leave
        // partial data in the previous project's fallback cache.
        var history = reset || replaced(1) ? [:] : self.history
        var posts = reset || replaced(2) ? [:] : self.posts
        var historyFailure: Date?
        var boardFailure: Date?

        // Only bridge brief lock/journal races. Missing files, changed file
        // identities and incompatible schemas must not resurrect old messages.
        func canRetain(_ error: any Error, since: Date, source: URL, stamp: DatabaseStamp) -> Bool {
            guard (error as? ReadFailure)?.isTransient == true,
                  (0..<30).contains(now.timeIntervalSince(since)),
                  let file = FileStamp(source), let index = FileStamp(location.state) else { return false }
            return stamp.main?.sameFile(as: file) == true && stamps[0].main?.sameFile(as: index) == true
        }

        var notices: [String] = []
        if let selected, !catalog.projects.contains(where: { $0.id == selected }) {
            notices.append("The selected project is unavailable.")
        }
        if historyChanged && (!trees.isEmpty || newer[.history] != nil) {
            do {
                if let file = newer[.history] { throw ReadFailure.newerVersion(file) }
                let db = try ReadOnlyDatabase(location.history)
                let reader = try HistoryReader(db)
                var next: [String: ThreadHistory] = [:]
                for tree in trees {
                    try Task.checkCancellation()
                    for member in tree.members {
                        let page = max(0, min(pages[tree.id, default: 0], 10_000))
                        next[member.id] = try reader.read(member, cached: history[member.id], pages: page)
                    }
                }
                try db.validate()
                history = next
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let since = historyFailureSince ?? now
                historyFailure = since
                if !history.isEmpty, canRetain(error, since: since, source: location.history, stamp: stamps[1]) {
                    history = retainedHistory(in: trees)
                } else {
                    history = [:]
                }
                let cached = history.values.contains { !$0.records.isEmpty } ? " Showing last known messages." : ""
                notices.append(SourceError("Turn history", error).message + cached + " Agent status unavailable.")
            }
        }
        // Catalog updates can add/remove tasks without changing board data.
        // Otherwise, reuse posts across status-only updates and re-resolve
        // their participants against the current task in TaskAssembler.
        let boardsChanged = boardFileChanged || posts.count != trees.count || trees.contains { posts[$0.id] == nil }
        if boardsChanged && (!trees.isEmpty || newer[.board] != nil) {
            if stamps[2].main == nil && newer[.board] == nil {
                posts = [:] // An empty Codex home may never have used a board.
            } else {
                do {
                    if let file = newer[.board] { throw ReadFailure.newerVersion(file) }
                    let db = try ReadOnlyDatabase(location.board)
                    let reader = try BoardReader(db)
                    var next: [String: [BoardPost]] = [:]
                    for tree in trees {
                        try Task.checkCancellation()
                        next[tree.id] = try reader.posts(in: tree)
                    }
                    try db.validate()
                    posts = next
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let since = boardFailureSince ?? now
                    boardFailure = since
                    if !posts.isEmpty, canRetain(error, since: since, source: location.board, stamp: stamps[2]) {
                        let ids = Set(trees.map(\.id))
                        posts = posts.filter { ids.contains($0.key) }
                    } else {
                        posts = [:]
                    }
                    let cached = posts.values.contains { !$0.isEmpty } ? " Showing last known posts." : ""
                    notices.append(SourceError("Message board", error).message + cached)
                }
            }
        }
        let tasks = try makeTasks(trees, history: history, posts: posts, now: now, historyIsCurrent: historyFailure == nil)
        let output = WatchSnapshot(projects: catalog.projects, projectID: selected, tasks: tasks, notices: notices,
                                   historyIsCurrent: historyFailure == nil, boardIsCurrent: boardFailure == nil)
        self.catalog = catalog
        self.history = history
        self.posts = posts
        indexFailureSince = nil
        historyFailureSince = historyFailure
        boardFailureSince = boardFailure
        last = output
        lastStamps = stamps
        lastPages = pages
        lastCheck = now
        return output
    }

    private func sameSources(as previous: [DatabaseStamp]) -> Bool {
        let urls = [location.state, location.history, location.board]
        guard previous.count == urls.count else { return false }
        return zip(previous, urls).allSatisfy { stamp, url in
            switch (stamp.main, FileStamp(url)) {
            case let (before?, after?): before.sameFile(as: after)
            case (nil, nil): true
            default: false
            }
        }
    }

    private func makeTasks(_ trees: [TaskTree], history: [String: ThreadHistory], posts: [String: [BoardPost]],
                           now: Date, historyIsCurrent: Bool) throws -> [WorkTask] {
        try trees.map { tree in
            try Task.checkCancellation()
            return TaskAssembler(tree).make(history: history, posts: posts[tree.id] ?? [], now: now,
                                            historyIsCurrent: historyIsCurrent)
        }.sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id }
    }

    /// The catalog may have changed while the history database was busy.
    /// Don't carry messages across task moves, removed agents or rotated rollouts.
    private func retainedHistory(in trees: [TaskTree]) -> [String: ThreadHistory] {
        let old = Dictionary(uniqueKeysWithValues: (catalog?.trees ?? []).map { ($0.id, $0) })
        var retained: [String: ThreadHistory] = [:]
        for tree in trees {
            guard let prior = old[tree.id] else { continue }
            let projections = Dictionary(uniqueKeysWithValues: prior.members.map { ($0.id, $0.historyID) })
            for member in tree.members where projections[member.id] == member.historyID {
                retained[member.id] = history[member.id]
            }
        }
        return retained
    }
}
