import XCTest
import SQLite3
@testable import AgentWatchCore

@MainActor
final class ReaderTests: XCTestCase {
    func testNewerIndexOverridesWarmCacheAndNeverOpensUnknownFiles() async throws {
        let f = try Fixture()
        try f.add("a", title: "Previously active")
        try f.turn("a")
        let reader = CodexReader(location: f.location)
        func read() async throws -> WatchSnapshot {
            try await reader.snapshot(projectID: "store", now: Fixture.now)
        }
        for name in ["state_4.sqlite", "state_6.sqlite-wal", "state_7.sqlite.bak", "other_state_9.sqlite"] {
            try Data().write(to: f.directory.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(at: f.directory.appendingPathComponent("state_20.sqlite"),
                                                withIntermediateDirectories: false)
        let initial = try await read()
        XCTAssertEqual(initial.tasks.first?.activeCount, 1)
        for version in [6, 10] {
            let file = f.directory.appendingPathComponent("state_\(version).sqlite")
            let sentinel = Data("An unknown database must not be opened".utf8)
            try sentinel.write(to: file)
            do {
                _ = try await read()
                XCTFail("A newer thread index must not leave stale tasks Live")
            } catch let error as SourceError {
                XCTAssertTrue(error.message.contains(file.lastPathComponent), error.message)
                XCTAssertTrue(error.message.contains("unsupported"), error.message)
            }
            XCTAssertEqual(try Data(contentsOf: file), sentinel)
        }
        f.close(.state)
        let old = f.directory.appendingPathComponent("saved-index")
        try FileManager.default.moveItem(at: f.location.state, to: old)
        do {
            _ = try await read()
            XCTFail("A future-only index is unsupported, not missing")
        } catch let error as SourceError {
            XCTAssertTrue(error.message.contains("state_10.sqlite"), error.message)
        }
        for version in [6, 10] {
            try FileManager.default.removeItem(at: f.directory.appendingPathComponent("state_\(version).sqlite"))
        }
        try FileManager.default.moveItem(at: old, to: f.location.state)
        let recovered = try await read()
        XCTAssertEqual(recovered.tasks.first?.activeCount, 1)
        XCTAssertTrue(recovered.notices.isEmpty)
    }

    func testNewerHistoryAndBoardSuppressOnlyTheIncompatibleSourceAndRecover() async throws {
        let f = try Fixture()
        try f.add("task", title: "Project")
        try f.turn("task")
        try f.item("task", 5, "agentMessage", ["text": "Update"])
        try f.post("post", task: "task", author: "/root", sender: "task", text: "Post")
        let reader = CodexReader(location: f.location)
        func read() async throws -> WatchSnapshot {
            try await reader.snapshot(projectID: "store", now: Fixture.now)
        }
        let initial = try await read()
        XCTAssertEqual(initial.tasks.first?.activities.count, 2)
        for filename in ["thread_history_2.sqlite", "agent_message_board_2.sqlite"] {
            let url = f.directory.appendingPathComponent(filename)
            try Data().write(to: url)
            let partial = try await read()
            let history = filename.hasPrefix("thread_history")
            XCTAssertEqual(partial.historyIsCurrent, !history)
            XCTAssertEqual(partial.boardIsCurrent, history)
            XCTAssertTrue(partial.notices.contains { $0.contains(filename) })
            XCTAssertEqual(partial.tasks.first?.activities.compactMap(\.text), [history ? "Post" : "Update"])
            XCTAssertEqual(partial.tasks.first?.activeCount, history ? 0 : 1)
            try FileManager.default.removeItem(at: url)
            let recovered = try await read()
            XCTAssertEqual(recovered.tasks.first?.activities.count, 2)
            XCTAssertTrue(recovered.notices.isEmpty)
        }
    }

    func testInvalidBoardDeletionSchemaCannotResurrectWithdrawnMessages() async throws {
        let f = try Fixture()
        try f.add("a", title: "Example")
        try f.item("a", 1, "agentMessage", ["text": "History still available"])
        try f.post("p", task: "a", author: "/root", sender: "a", text: "Hidden post")
        try f.exec(.board, "INSERT INTO deleted_boards VALUES('a')")
        let reader = CodexReader(location: f.location)
        func read() async throws -> WatchSnapshot {
            try await reader.snapshot(projectID: "store", now: Fixture.now)
        }
        let initial = try await read()
        XCTAssertEqual(initial.tasks.first?.activities.compactMap(\.text), ["History still available"])
        for sql in ["ALTER TABLE deleted_boards RENAME COLUMN board TO board_id",
                    "ALTER TABLE deleted_boards RENAME TO unavailable_deletions"] {
            try f.exec(.board, sql)
            let invalid = try await read()
            XCTAssertEqual(invalid.tasks.first?.activities.compactMap(\.text), ["History still available"])
            XCTAssertFalse(invalid.boardIsCurrent)
            XCTAssertTrue(invalid.notices.contains { $0.contains("Message board") && $0.contains("unsupported") })
        }
        try f.exec(.board, """
            ALTER TABLE unavailable_deletions RENAME TO deleted_boards;
            ALTER TABLE deleted_boards RENAME COLUMN board_id TO board;
            """)
        let restored = try await read()
        XCTAssertTrue(restored.notices.isEmpty)
        XCTAssertFalse(restored.tasks.flatMap(\.activities).contains { $0.kind == .board })
    }

    func testFutureOnlyBoardAndHistoryAreNotMistakenForAnUnusedBoard() async throws {
        let f = try Fixture(sources: [.state])
        try f.add("task", title: "Example")
        // Don't share the fixture writer's writable WAL mapping with the reader.
        f.close(.state)
        for file in ["agent_message_board_2.sqlite", "thread_history_3.sqlite"] {
            try Data("Unsupported version".utf8).write(to: f.directory.appendingPathComponent(file))
        }
        let before = try f.snapshotFiles()
        let data = try await CodexReader(location: f.location).snapshot(projectID: "store", now: Fixture.now)
        XCTAssertFalse(data.boardIsCurrent)
        XCTAssertFalse(data.historyIsCurrent)
        XCTAssertTrue(data.notices.contains { $0.contains("agent_message_board_2.sqlite") })
        XCTAssertTrue(data.notices.contains { $0.contains("thread_history_3.sqlite") })
        XCTAssertEqual(data.tasks.first?.agents.first?.state, .unknown)
        XCTAssertEqual(data.tasks.first?.activities, [])
        XCTAssertEqual(try f.snapshotFiles(), before)
    }

    func testUnavailableContactLabelsAreNotSearchableMessageText() async throws {
        let f = try Fixture()
        try f.add("cart", title: "Cart")
        try f.add("qa", parent: "cart", path: "/root/qa")
        try f.item("cart", 2, "subAgentActivity", ["kind": "started", "agentThreadId": "qa"])
        try f.item("cart", 3, "subAgentActivity", ["kind": "interacted", "agentThreadId": "qa"])
        let reader = CodexReader(location: f.location)
        let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let cart = try XCTUnwrap(first.tasks.first)
        for query in ["sign", "text unavailable", "Message text"] {
            XCTAssertFalse(cart.matches(query))
            XCTAssertTrue(cart.feed(for: nil, search: query).isEmpty)
        }
        XCTAssertEqual(cart.feed(for: nil, search: "/root/qa").count, 2)
        XCTAssertEqual(cart.feed(for: nil, kinds: [.assignment], search: "QA").count, 1)
        try f.item("cart", 4, "agentMessage", ["text": "Check the sign-in page"])
        let second = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let updated = try XCTUnwrap(second.tasks.first)
        XCTAssertTrue(updated.matches("sign"))
        XCTAssertEqual(updated.feed(for: nil, search: "sign").map(\.kind), [.progress])
    }

    func testSecretKeyAndEscapedJSONAreMaskedBeforeDisplayAndSearch() async throws {
        let f = try Fixture()
        let input = #"SECRET_KEY=fictional {\"password\":\"fictional phrase\",\"mode\":\"ok\"}"#
        let expected = #"[redacted] {[redacted],\"mode\":\"ok\"}"#
        try f.add("task", title: input)
        try f.item("task", 1, "agentMessage", ["text": input])
        try f.post("post", task: "task", author: "/root", sender: "task", text: input)
        let reader = CodexReader(location: f.location)
        for mask in [true, false, true] {
            let snapshot = try await reader.snapshot(projectID: "store", now: Fixture.now, redactTaskTitles: mask)
            let task = try XCTUnwrap(snapshot.tasks.first)
            XCTAssertEqual(task.title, mask ? expected : input)
            XCTAssertEqual(task.activities.compactMap(\.text), [expected, expected])
            XCTAssertEqual(task.activities.map(\.summary), [expected, expected])
            XCTAssertTrue(task.feed(for: nil, search: "fictional").isEmpty)
        }
    }

    func testMaskingSurvivesReaderCachingAndOptingOutOfTitleMasking() async throws {
        let f = try Fixture()
        let input = #"Check AWS_SECRET_ACCESS_KEY="fictional phrase" and https://demo:fictional@localhost/docs"#
        let expected = "Check [redacted] and https://[redacted]@localhost/docs"
        try f.add("task", title: input)
        try f.item("task", 1, "agentMessage", ["text": input])
        try f.post("post", task: "task", author: "/root", sender: "task", text: input)
        let reader = CodexReader(location: f.location)
        for mask in [true, false, true] {
            let data = try await reader.snapshot(projectID: "store", now: Fixture.now, redactTaskTitles: mask)
            let task = try XCTUnwrap(data.tasks.first)
            XCTAssertEqual(task.title, mask ? expected : input.clipped(80))
            XCTAssertEqual(task.activities.compactMap(\.text), [expected, expected])
            XCTAssertEqual(task.activities.map(\.summary), [expected, expected])
            XCTAssertEqual(task.matches("fictional"), !mask)
            XCTAssertTrue(task.feed(for: nil, search: "fictional").isEmpty)
        }
    }

    func testArchivedAncestorsOnlyBridgeTheirOwnUnarchivedDescendants() async throws {
        let f = try Fixture()
        try f.add("root", title: "Checkout")
        try f.turn("root", status: "completed")
        try f.add("qa", parent: "root", path: "/root/qa")
        try f.add("test", parent: "qa", path: "/root/qa/test")
        try f.add("browser", parent: "test", path: "/root/qa/test/browser", cwd: "/code/store-other")
        try f.turn("browser")
        try f.item("browser", 2, "agentMessage", ["text": "Running browser checks"])
        try f.item("qa", 2, "agentMessage", ["text": "Archived update"])
        try f.add("hidden", title: "Archived root")
        try f.add("outside", parent: "hidden", path: "/root/elsewhere")
        try f.turn("outside")
        let reader = CodexReader(location: f.location)
        let original = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(original.tasks.first { $0.id == "root" }?.activeCount, 1)
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id IN ('qa','test','hidden')")
        let next = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(next.tasks.map(\.id), ["root"])
        let task = try XCTUnwrap(next.tasks.first)
        XCTAssertEqual(task.agents.map(\.id), ["root", "browser"])
        XCTAssertEqual(task.agents.last?.parentID, "test", "Do not credit the lead as the direct parent")
        XCTAssertEqual(task.agents.last?.depth, 3)
        XCTAssertEqual(task.activities.compactMap(\.text), ["Running browser checks"])
        XCTAssertEqual(task.activeCount, 1)
        XCTAssertFalse(task.isFinished)
        let other = try await reader.snapshot(projectID: "other", now: Fixture.now)
        XCTAssertTrue(other.tasks.isEmpty)
    }

    func testContactMetadataKeepsIDOnlyPeersAndAllDistinctRecipients() async throws {
        let f = try Fixture()
        try f.add("task", title: "Team")
        try f.add("qa", parent: "task", path: "/root/qa")
        try f.add("old", parent: "task", path: "/root/qa")
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='old'")
        try f.add("other", title: "Other team")
        try f.add("outside", parent: "other", path: "/root/qa")
        try f.item("task", 1, "subAgentActivity", ["kind": "interacted", "agentThreadId": "old"])
        try f.item("task", 2, "collabAgentToolCall",
                   ["tool": "spawnAgent", "status": "completed", "receiverThreadIds": ["old"]])
        try f.item("task", 3, "collabAgentToolCall",
                   ["tool": "sendMessage", "status": "completed", "prompt": "never display",
                    "receiverThreadIds": ["task", "old", "qa", "qa", "", " ", NSNull(), 42, "outside"]])
        try f.item("task", 4, "subAgentActivity", ["kind": "interacted", "agentThreadId": "task"])
        try f.item("task", 5, "collabAgentToolCall",
                   ["tool": "sendInput", "status": "completed", "receiverThreadIds": []])
        try f.item("task", 6, "subAgentActivity", ["kind": "started"])
        try f.item("task", 7, "subAgentActivity", ["kind": "started", "agentThreadId": 123])
        try f.item("task", 8, "collabAgentToolCall",
                   ["tool": "sendMessage", "status": "completed", "receiverThreadIds": "not an array"])
        let snapshot = try await CodexReader(location: f.location).snapshot(projectID: "store", now: Fixture.now)
        let task = try XCTUnwrap(snapshot.tasks.first { $0.id == "task" })
        XCTAssertEqual(task.agents.map(\.id), ["task", "qa"])
        XCTAssertEqual(task.activities.map(\.id), ["task:i3", "task:i2", "task:i1"])
        XCTAssertEqual(task.activities.map(\.kind), [.direct, .assignment, .direct])
        XCTAssertTrue(task.activities.allSatisfy { $0.text == nil && !$0.summary.contains("never display") })
        let peers = try XCTUnwrap(task.activities.first?.targets)
        XCTAssertEqual(peers.map(\.name), ["Agent (unverified)", "QA", "Agent (unverified)"])
        XCTAssertEqual(Set(peers.map(\.id)).count, 3)
        XCTAssertEqual(peers.first, task.activities.last?.targets.first)
        XCTAssertEqual(task.feed(for: "qa", search: "").map(\.id), ["task:i3"])
        XCTAssertTrue(task.feed(for: "outside", search: "").isEmpty, "Never resolve an ID against another task")
        XCTAssertEqual(ActivityGroup.grouped(task.activities).count, 3)
    }

    func testTemporaryFallbackExpiresAndDoesNotCrossProjectBoundaries() async throws {
        let f = try Fixture()
        try f.add("task", title: "One")
        try f.add("other-task", title: "Two", cwd: "/code/store-other")
        try f.item("task", 10, "agentMessage", ["text": "Update"])
        try f.post("a", task: "task", author: "/root", sender: "task", text: "Post")
        let reader = CodexReader(location: f.location)
        func read(_ seconds: TimeInterval, _ project: String = "store") async throws -> WatchSnapshot {
            try await reader.snapshot(projectID: project, now: Fixture.now.addingTimeInterval(seconds))
        }
        let original = try await read(0)
        XCTAssertEqual(original.tasks.first?.activities.count, 2)
        let boardMarker = try f.markChanging(.board)
        let historyMarker = try f.markChanging(.history)
        let partial = try await read(1)
        XCTAssertEqual(partial.tasks.first?.activities, original.tasks.first?.activities)
        XCTAssertEqual(partial.notices.count, 2)
        let expired = try await read(40)
        XCTAssertEqual(expired.tasks.first?.activities.count, 0)
        try FileManager.default.removeItem(at: historyMarker)
        try FileManager.default.removeItem(at: boardMarker)
        let recovered = try await read(41)
        XCTAssertEqual(recovered, original)

        _ = try f.markChanging(.board)
        _ = try f.markChanging(.history)
        let other = try await read(42, "other")
        XCTAssertEqual(other.tasks.map(\.id), ["other-task"])
        XCTAssertEqual(other.tasks.first?.activities.count, 0)
        let back = try await read(43)
        XCTAssertEqual(back.tasks.first?.activities.count, 0, "Do not restore old data across project changes")
    }

    func testTemporaryFallbackRejectsReplacedFilesAndIncompatibleSources() async throws {
        let f = try Fixture()
        try f.add("task", title: "File changes")
        try f.item("task", 10, "agentMessage", ["text": "Update"])
        try f.post("a", task: "task", author: "/root", sender: "task", text: "Post")
        f.close(.board)
        let reader = CodexReader(location: f.location)
        let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(first.tasks.first?.activities.count, 2)
        // Copy to a new inode at the same path before simulating a busy read.
        let original = f.directory.appendingPathComponent("previous-board.sqlite")
        try FileManager.default.moveItem(at: f.location.board, to: original)
        try FileManager.default.copyItem(at: original, to: f.location.board)
        _ = try f.markChanging(.board)
        try f.exec(.history, "ALTER TABLE thread_items RENAME TO unavailable_items")
        let next = try await reader.snapshot(projectID: "store", now: Fixture.now.addingTimeInterval(1))
        XCTAssertEqual(next.tasks.first?.activities.count, 0)
        XCTAssertTrue(next.notices.contains { $0.contains("unsupported schema") })
        XCTAssertFalse(next.notices.contains { $0.contains("last known") })
        XCTAssertTrue(ReadFailure.sqlite(SQLITE_BUSY).isTransient)
        XCTAssertTrue(ReadFailure.sqlite(SQLITE_LOCKED | (1 << 8)).isTransient)
        XCTAssertFalse(ReadFailure.sqlite(SQLITE_CORRUPT).isTransient)
        XCTAssertFalse(ReadFailure.missing.isTransient)
    }

    func testTemporaryFallbackFollowsTheCurrentTeamAndProjection() async throws {
        let f = try Fixture()
        try f.add("task", title: "Original team")
        try f.add("second", title: "Second team")
        for peer in ["moved", "rotated", "gone", "still"] {
            try f.add(peer, parent: "task", path: "/root/" + peer)
            try f.item(peer, 2, "agentMessage", ["text": "Update from " + peer])
        }
        let reader = CodexReader(location: f.location)
        let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(first.tasks.flatMap(\.activities).count, 4)
        _ = try f.markChanging(.history)
        try f.exec(.state, """
            UPDATE threads SET archived=1 WHERE id='gone';
            UPDATE threads SET rollout_path='rotated_\(UUID().uuidString).jsonl' WHERE id='rotated';
            UPDATE thread_spawn_edges SET parent_thread_id='second' WHERE child_thread_id='moved';
            """)
        let partial = try await reader.snapshot(projectID: "store", now: Fixture.now.addingTimeInterval(1))
        XCTAssertEqual(partial.tasks.flatMap(\.activities).map(\.id), ["still:i2"])
        XCTAssertEqual(partial.tasks.first(where: { $0.id == "second" })?.activities.count, 0)
    }

    func testUnavailableProjectNeverFallsBackOrReassignsExplicitTasks() async throws {
        let f = try Fixture()
        try f.add("mine", title: "Mine")
        try f.exec(.state, "UPDATE threads SET project_id='store' WHERE id='mine'")
        try f.add("theirs", title: "Another team", cwd: "/code/store-other")
        try f.post("p", task: "mine", author: "/root", sender: "mine", text: "For this project only")
        let reader = CodexReader(location: f.location)
        let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(first.tasks.map(\.id), ["mine"])
        // "other" has the same directory as a secondary root.
        try f.exec(.state, "DELETE FROM projects WHERE id='store'")
        for client in [reader, CodexReader(location: f.location)] {
            let missing = try await client.snapshot(projectID: "store", now: Fixture.now)
            XCTAssertEqual(missing.projectID, "store")
            XCTAssertNil(missing.project)
            XCTAssertTrue(missing.tasks.isEmpty)
            XCTAssertTrue(missing.notices.contains { $0.contains("unavailable") })
            XCTAssertEqual(missing.projects.map(\.id), ["other"])
        }
        let other = try await CodexReader(location: f.location).snapshot(projectID: nil, now: Fixture.now)
        XCTAssertEqual(other.projectID, "other", "First launch without a preference should still choose a project")
        XCTAssertEqual(other.tasks.map(\.id), ["theirs"])
        XCTAssertEqual(other.project?.taskCount, 1)
        try f.exec(.state, "INSERT INTO projects VALUES('store','Restored')")
        let restored = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(restored.project?.name, "Restored")
        XCTAssertEqual(restored.tasks.map(\.id), ["mine"])
        XCTAssertTrue(restored.notices.isEmpty)
    }

    func testExplicitProjectSurvivesMissingFolderIndex() async throws {
        let f = try Fixture()
        try f.add("mine", title: "Only in store")
        try f.add("unmapped", title: "Do not infer ownership")
        try f.exec(.state, """
            UPDATE threads SET project_id='store' WHERE id='mine';
            UPDATE threads SET project_id='missing' WHERE id='unmapped';
            ALTER TABLE project_roots RENAME TO unavailable_roots;
            """)
        let reader = CodexReader(location: f.location)
        let selected = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(selected.project?.name, "Storefront")
        XCTAssertEqual(selected.tasks.map(\.id), ["mine"])
        XCTAssertFalse(selected.projects.contains { $0.id == "folder:/code/store" })
    }

    func testBoardSenderIDTakesPrecedenceOverReusedPaths() async throws {
        let f = try Fixture()
        try f.add("task", title: "Check")
        try f.add("current", parent: "task", path: "/root/qa")
        try f.turn("current", age: 100)
        try f.post("old", task: "task", author: "/root/qa", sender: "archived", text: "Old sender")
        try f.post("other", task: "task", author: "/root/qa", sender: "unlisted", text: "Different sender")
        try f.post("known", task: "task", author: "/root/qa", sender: "task", text: "Known lead", age: 5)
        try f.post("pathOnly", task: "task", author: "/root/qa", sender: "", text: "Path only", age: 20)
        let reader = CodexReader(location: f.location)
        let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let task = try XCTUnwrap(data.tasks.first)
        XCTAssertEqual(task.activities.count, 4)
        let old = try XCTUnwrap(task.activities.first { $0.text == "Old sender" }?.author)
        let other = try XCTUnwrap(task.activities.first { $0.text == "Different sender" }?.author)
        XCTAssertFalse(task.agents.contains { $0.id == old.id })
        XCTAssertNotEqual(old.id, other.id)
        XCTAssertTrue(old.name.contains("unverified"))
        XCTAssertEqual(old.path, "/root/qa")
        XCTAssertEqual(task.feed(for: "current", search: "").compactMap(\.text), ["Path only"])
        XCTAssertEqual(task.feed(for: "task", search: "").compactMap(\.text), ["Known lead"])
        let current = try XCTUnwrap(task.agents.first { $0.id == "current" })
        XCTAssertEqual(current.summary, "Path only")
        XCTAssertEqual(current.lastActive, Fixture.now.addingTimeInterval(-20))

        // Now an agent leaves, and another takes over its path without a board write.
        try f.post("last", task: "task", author: "/root/qa", sender: "current", text: "Before handover")
        let known = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(known.tasks.first?.activities.first?.author.id, "current")
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='current'")
        try f.add("new", parent: "task", path: "/root/qa")
        let replaced = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let updated = try XCTUnwrap(replaced.tasks.first)
        XCTAssertEqual(updated.feed(for: "new", search: "").compactMap(\.text), ["Path only"])
        XCTAssertTrue(try XCTUnwrap(updated.activities.first?.author.name).contains("unverified"))
    }

    func testPollAndManualRefreshReconcileEditsDeletionsAndAppends() async throws {
        let f = try Fixture()
        try f.add("a", title: "Live")
        try f.turn("a")
        try f.post("p", task: "a", author: "/root", sender: "a", text: "Old board")
        try f.item("a", 3, "agentMessage", ["phase": "commentary", "text": "Deleted"])
        try f.item("a", 4, "agentMessage", ["phase": "commentary", "text": "Old reply"])
        try f.item("a", 5, "collabAgentToolCall", ["tool": "wait", "status": "inProgress"])
        try f.item("a", 70, "agentMessage", ["phase": "commentary", "text": "Unchanged"])
        let poll = CodexReader(location: f.location)
        let manual = CodexReader(location: f.location)
        for reader in [poll, manual] {
            let before = try await reader.snapshot(projectID: "store", now: Fixture.now)
            XCTAssertEqual(before.tasks.first?.activities.count, 4)
            XCTAssertEqual(before.tasks.first?.waitingCount, 1)
        }
        // All cursors and maximum ordinals stay unchanged.
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"New board"}',channel='edited' WHERE id='p'"#)
        try f.exec(.history, """
            DELETE FROM thread_items WHERE rollout_ordinal IN (3,5);
            UPDATE thread_items SET item_json='{"phase":"final_answer","text":"New reply"}' WHERE item_id='i4';
            """)
        for (reader, force) in [(poll, false), (manual, true)] {
            let next = try await reader.snapshot(projectID: "store", now: Fixture.now, force: force)
            let task = try XCTUnwrap(next.tasks.first)
            XCTAssertTrue(next.notices.isEmpty)
            XCTAssertEqual(task.activities.compactMap(\.text).sorted(), ["New board", "New reply", "Unchanged"])
            XCTAssertEqual(task.activities.first { $0.kind == .board }?.channel, "edited")
            XCTAssertEqual(task.activities.first { $0.kind == .result }?.summary, "New reply")
            XCTAssertEqual(task.waitingCount, 0)
            XCTAssertFalse(task.matches("Deleted"))
        }
        // A new append must not mask an edit or removal earlier in the same turn.
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"Corrected again"}' WHERE id='p'"#)
        try f.post("q", task: "a", author: "/root", sender: "a", text: "Appended")
        try f.exec(.history, "DELETE FROM thread_items WHERE item_id='i4'")
        try f.item("a", 71, "agentMessage", ["phase": "commentary", "text": "New update"])
        let fresh = try await CodexReader(location: f.location).snapshot(projectID: "store", now: Fixture.now)
        let after = try await poll.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(after, fresh)
        XCTAssertEqual(after.tasks.first?.activities.compactMap(\.text).sorted(),
                       ["Appended", "Corrected again", "New update", "Unchanged"])
    }

    func testWithdrawnMessagesDisappearFromEarlierPagesAndRevisions() async throws {
        let f = try Fixture()
        try f.add("a", title: "Earlier")
        try f.turn("a")
        for n in [2, 3, 4, 5, 2000] {
            try f.item("a", n, "agentMessage", ["text": "Message \(n)", "phase": "commentary"])
        }
        try f.post("p", task: "a", author: "/root", sender: "a", text: "Withdrawn")
        let reader = CodexReader(location: f.location)
        let pages = ["a": 1]
        let before = try await reader.snapshot(projectID: "store", pages: pages, now: Fixture.now)
        XCTAssertEqual(before.tasks.first?.activities.count, 6)
        try f.exec(.history, """
            UPDATE thread_items SET item_json='not json',updated_at_ordinal=2001 WHERE item_id='i2';
            UPDATE thread_items SET item_type='reasoning',updated_at_ordinal=2002 WHERE item_id='i3';
            UPDATE thread_items SET item_json='{"text":" "}',updated_at_ordinal=2003 WHERE item_id='i4';
            UPDATE thread_items SET item_json='{"text":"Revised"}' WHERE item_id='i5';
            """)
        try f.exec(.board, "UPDATE posts SET payload='{}' WHERE id='p'")
        let after = try await reader.snapshot(projectID: "store", pages: pages, now: Fixture.now)
        XCTAssertTrue(after.notices.isEmpty)
        XCTAssertEqual(after.tasks.first?.activities.compactMap(\.text), ["Message 2000", "Revised"])
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"Visible again"}' WHERE id='p'"#)
        let restored = try await reader.snapshot(projectID: "store", pages: pages, now: Fixture.now)
        XCTAssertEqual(restored.tasks.first?.activities.first?.text, "Visible again")
    }

    func testTitlesAreMaskedBeforeAnyShortening() async throws {
        let f = try Fixture()
        let prefix = "Fix the staging deployment error for checkout using token="
        let fake = "ghp_" + String(repeating: "X", count: 36)
        try f.add("named", title: prefix + fake)
        try f.add("fallback")
        // A long whitespace run puts the token at the old SQL preview boundary
        // but well inside the displayed title after whitespace normalization.
        let fallback = "Check" + String(repeating: " ", count: 216) + "token=" + fake
        try f.exec(.state, "UPDATE threads SET name=NULL, title='\(fallback)' WHERE id='fallback'")
        let reader = CodexReader(location: f.location)
        let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.tasks.first { $0.id == "named" }?.title, prefix + "[redacted]")
        XCTAssertEqual(data.tasks.first { $0.id == "fallback" }?.title, "Check token=[redacted]")
        XCTAssertFalse(data.tasks.contains { $0.matches("ghp_") })
    }

    func testConcurrentTasksKeepAgentsAndNotificationsSeparate() async throws {
        let fixture = try Fixture()
        for name in ["checkout", "invoices"] {
            try fixture.add(name, title: name, cwd: "/code/store/web")
            try fixture.add(name + "-qa", parent: name, path: "/root/qa", cwd: "/work/elsewhere")
            try fixture.add(name + "-api", parent: name, path: "/root/api")
            try fixture.turn(name)
            try fixture.turn(name + "-qa")
            try fixture.turn(name + "-api", status: "completed")
            try fixture.post("same", task: name, author: "/root/qa", sender: name + "-qa",
                             targets: ["/root/api"], text: "Read only \(name)")
        }
        try fixture.add("nested", parent: "checkout-qa", path: "/root/qa/qa")
        try fixture.turn("nested", status: "completed")
        try fixture.add("side", title: "Separate project", cwd: "/code/store-other")
        try fixture.add("override", title: "Explicit membership", cwd: "/code/store")
        try fixture.exec(.state, "UPDATE threads SET project_id='other' WHERE id='override'")
        try fixture.add("not-store", title: "Similar prefix", cwd: "/code/storefront")
        try fixture.add("attached", title: "Internal")
        try fixture.exec(.state, "UPDATE threads SET attached_thread_parent_id='checkout' WHERE id='attached'")
        try fixture.add("guardian", title: "Guardian")
        try fixture.exec(.state, "UPDATE threads SET thread_source='guardian_review' WHERE id='guardian'")
        try fixture.add("old", title: "Archived")
        try fixture.exec(.state, "UPDATE threads SET archived=1 WHERE id='old'")
        let reader = CodexReader(location: fixture.location)
        let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.notices, [])
        XCTAssertEqual(Set(data.tasks.map(\.id)), ["checkout", "invoices"])
        let a = try XCTUnwrap(data.tasks.first { $0.id == "checkout" })
        let b = try XCTUnwrap(data.tasks.first { $0.id == "invoices" })
        XCTAssertEqual(a.agents.count, 4)
        XCTAssertEqual(a.agents.last?.depth, 2)
        XCTAssertEqual(a.activeCount, 2)
        XCTAssertEqual(a.activities.first?.targets.first?.id, "checkout-api")
        XCTAssertEqual(a.activities.first?.author.name, "QA")
        XCTAssertEqual(b.activities.first?.author.name, "QA")
        XCTAssertNotEqual(a.activities.first?.id, b.activities.first?.id)
        XCTAssertTrue(a.feed(for: "invoices-qa", search: "").isEmpty)
        XCTAssertTrue(a.feed(for: "nested", search: "").isEmpty)
        XCTAssertEqual(b.feed(for: "invoices-api", kinds: [.board], search: "inVOICes").count, 1)
        let other = try await reader.snapshot(projectID: "other", now: Fixture.now)
        XCTAssertEqual(Set(other.tasks.map(\.id)), ["side", "override"])
        XCTAssertTrue(other.tasks.flatMap(\.activities).isEmpty)
    }

    func testReadOnlyColdAndWALNoSidecarCreationNoCodexWrites() async throws {
        let f = try Fixture()
        try f.add("a", title: "Example")
        try f.turn("a")
        try f.post("p1", task: "a", author: "/root", sender: "a", text: "All good")
        f.close(.board)
        let reader = CodexReader(location: f.location)
        try await f.withLiveWriter {
            let before = try f.snapshotFiles()
            XCTAssertFalse(before.keys.contains("agent_message_board_1.sqlite-shm"))
            XCTAssertTrue(before.keys.contains("state_5.sqlite-shm"))
            XCTAssertTrue(before.keys.contains("thread_history_1.sqlite-shm"))
            let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
            XCTAssertTrue(first.notices.isEmpty)
            XCTAssertEqual(first.tasks.first?.activities.first?.text, "All good")
            XCTAssertEqual(first.tasks.first?.title, "From the WAL")
            XCTAssertEqual(first.tasks.first?.waitingCount, 1)
            let after = try f.snapshotFiles()
            XCTAssertEqual(Set(before.keys), Set(after.keys))
            for (key, value) in before {
                XCTAssertTrue(value == after[key], "Read changed \(key)")
            }
        }
        let db = try ReadOnlyDatabase(f.location.state)
        XCTAssertThrowsError(try db.query("UPDATE threads SET title='test'", row: { _ in })) {
            XCTAssertEqual($0 as? ReadFailure, .notReadOnly)
        }
        var queryOnly: Int64 = 0
        try db.query("PRAGMA query_only") { queryOnly = $0.number(0) }
        XCTAssertEqual(queryOnly, 1)
        let cold = try f.snapshotFiles()
        _ = try await reader.snapshot(projectID: "store", now: Fixture.now, force: true)
        let next = try f.snapshotFiles()
        XCTAssertEqual(cold.keys.sorted(), next.keys.sorted())
        XCTAssertEqual(cold["thread_history_1.sqlite"], next["thread_history_1.sqlite"])
    }

    func testIdleOpenEdgeDoesNotIndicateActivityAndSplitProjectionUsesLatestID() async throws {
        let f = try Fixture()
        let projection = UUID().uuidString.lowercased()
        try f.add("lead", title: "Test", rollout: "/local/rollout-2026-lead_\(projection).jsonl")
        try f.turn("lead", status: "interrupted")
        try f.turn(projection)
        try f.add("qa", parent: "lead", path: "/root/qa")
        try f.turn("qa", status: "completed")
        try f.item("qa", 4, "agentMessage", ["phase":"final_answer", "text":"Found a defect."])
        try f.add("old", parent: "lead", path: "/root/old")
        try f.turn("old", age: 900)
        try f.add("unconfirmed", parent: "lead", path: "/root/idle")
        let reader = CodexReader(location: f.location)
        let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let states = try XCTUnwrap(first.tasks.first).agents
        XCTAssertEqual(states.first { $0.id == "lead" }?.state, .active)
        XCTAssertEqual(states.first { $0.id == "qa" }?.state, .finished)
        XCTAssertEqual(states.first { $0.id == "old" }?.state, .quiet)
        XCTAssertEqual(states.first { $0.id == "unconfirmed" }?.state, .unknown)
        XCTAssertEqual(first.tasks.first?.activities.first?.targets.first?.id, "lead")
        let second = try await reader.snapshot(projectID: "store", now: Fixture.now.addingTimeInterval(360))
        XCTAssertEqual(second.tasks.first?.activeCount, 0)
    }

    func testLiveDataAppendsRevisionsAndTombstones() async throws {
        let f = try Fixture()
        try f.add("a", title: "One")
        try f.turn("a")
        try f.item("a", 1, "collabAgentToolCall", ["tool":"wait", "status":"inProgress"])
        try f.post("m1", task: "a", author: "/root", sender: "a", text: "First")
        let reader = CodexReader(location: f.location)
        var data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.tasks.first?.waitingCount, 1)
        try f.exec(.history, """
            UPDATE thread_items SET item_json='{"tool":"wait","status":"completed"}',updated_at_ordinal=2
            WHERE thread_id='a' AND item_id='i1'
            """)
        try f.post("m2", task: "a", author: "/root", sender: "a", topic: "m1", text: "Second")
        data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.tasks.first?.activeCount, 1)
        XCTAssertEqual(data.tasks.first?.activities.compactMap(\.text), ["Second", "First"])
        XCTAssertEqual(data.tasks.first?.activities.map(\.topicID), ["m1","m1"])
        try f.item("a", 5, "agentMessage", ["text":"New public update.", "phase":"commentary"])
        try f.exec(.board, "INSERT INTO deleted_boards VALUES('a')")
        try f.exec(.history, "UPDATE thread_turns SET status='completed',completed_at=1790000000")
        data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.tasks.first?.activities.compactMap(\.text), ["New public update."])
        XCTAssertEqual(data.tasks.first?.isFinished, true)
        try f.add("second", title: "Two")
        try f.turn("second")
        data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.tasks.count, 2)
    }

    func testContactGroupingPrivacyAndEarlierPages() async throws {
        let f = try Fixture()
        try f.add("a", title: "One")
        try f.add("q", parent: "a", path: "/root/qa")
        try f.turn("a")
        try f.turn("q")
        try f.item("a", 10, "agentMessage", ["phase":"commentary","text":"Earlier update"], age: 180)
        try f.item("a", 2010, "commandExecution", ["command":"hidden", "aggregatedOutput":"hidden"])
        try f.item("a", 2011, "reasoning", ["text":"hidden"])
        try f.item("a", 2012, "agentMessage", ["text":"gAAAA" + String(repeating:"k",count:128)])
        try f.item("a", 2013, "subAgentActivity", ["agentThreadId":"q","kind":"interacted"], age: 3)
        try f.item("q", 12, "subAgentActivity", ["agentThreadId":"a","kind":"interacted"], age: 2)
        try f.item("q", 13, "collabAgentToolCall", ["receiverThreadIds":["a"],"status":"completed","tool":"sendMessage","prompt":"hidden"])
        let reader = CodexReader(location: f.location)
        let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let task = try XCTUnwrap(data.tasks.first)
        XCTAssertTrue(task.hasEarlier)
        XCTAssertEqual(task.activities.count, 3)
        XCTAssertTrue(task.activities.allSatisfy { $0.text == nil && !$0.summary.contains("hidden") })
        let merged = ActivityGroup.grouped(task.activities)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.route, "QA ↔ Lead")
        XCTAssertEqual(merged.first?.label, "3 direct messages")
        let more = try await reader.snapshot(projectID: "store", pages:["a":1], now: Fixture.now)
        XCTAssertEqual(more.tasks.first?.activities.compactMap(\.text), ["Earlier update"])
        XCTAssertEqual(more.tasks.first?.hasEarlier, false)
    }

    func testCurrentWorkUsesOnlySafeMetadataAndNeverAnOldAssignment() async throws {
        let f = try Fixture()
        try f.add("a", title: "Cart")
        try f.turn("a", status: "completed", age: 12_000)
        try f.item("a", 2, "agentMessage", ["phase":"final_answer", "text":"Older task done."], age: 11_000)
        try f.item("a", 3, "fileChange", ["status":"completed","changes":[["path":"/old/Old.swift"]]], age: 11_000)
        try f.turn("a", ordinal: 4, age: 50)
        try f.item("a", 5, "commandExecution", [
            "command":"not the command", "aggregatedOutput":"not the output",
            "commandActions":[["type":"unknown"], ["type":"read","path":"/hidden/Checkout.swift"]]
        ])
        let reader = CodexReader(location: f.location)
        var result = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(result.tasks.first?.agents.first?.focus, "Read Checkout.swift")
        XCTAssertEqual(result.tasks.first?.summary, "Last public update: Older task done.")
        try f.item("a", 6, "fileChange", ["status":"completed","changes":[["path":"/hidden/Retry.swift","diff":"private"]]])
        try f.item("a", 7, "fileChange", ["status":"failed","changes":[["path":"/hidden/Failed.swift","diff":"private"]]])
        result = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(result.tasks.first?.agents.first?.focus, "Edited Retry.swift")
        XCTAssertEqual(result.tasks.first?.activities.compactMap(\.text), ["Older task done."])
        try f.item("a", 8, "collabAgentToolCall", ["tool":"wait", "status":"inProgress"])
        result = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(result.tasks.first?.agents.first?.focus, "Waiting for agents")
        result = try await reader.snapshot(projectID: "store", now: Fixture.now.addingTimeInterval(360))
        XCTAssertEqual(result.tasks.first?.agents.first?.state, .quiet)
    }

    func testMissingAndIncompatibleSourcesAreVisibleAndNeverCreated() async throws {
        let f = try Fixture(sources: [.state])
        let reader = CodexReader(location: f.location)
        try f.add("a", title: "One")
        let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(data.tasks.first?.agents.first?.state, .unknown)
        XCTAssertTrue(data.notices.contains { $0.contains("Turn history") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.location.board.path))
        let nowhere = CodexReader(location: CodexLocation(directory: f.directory.appendingPathComponent("absent")))
        do {
            _ = try await nowhere.snapshot(projectID: nil)
            XCTFail("Missing index must be reported")
        } catch let error as SourceError {
            XCTAssertTrue(error.message.contains("not found"))
        }
        try f.exec(.state, "ALTER TABLE threads RENAME TO other_table")
        do {
            _ = try await reader.snapshot(projectID: nil, force: true)
            XCTFail("Incompatible index must be reported")
        } catch let error as SourceError {
            XCTAssertTrue(error.message.contains("unsupported schema"))
        }
    }
}
