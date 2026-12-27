import AppKit
import SwiftUI
import XCTest
@testable import AgentWatchCore
@testable import AgentWatchUI

@MainActor
final class ViewerTests: XCTestCase {
    func testLowOrdinalsAfterHistoryRotationAreNewNotPagedHistory() async throws {
        let f = try Fixture()
        try f.add("root", title: "Long task")
        try f.turn("root", age: 200)
        try f.item("root", 4, "agentMessage", ["text": "Early"], age: 150)
        try f.item("root", 6_000, "agentMessage", ["text": "Before rotation"], age: 50)
        try f.post("anchor", task: "root", author: "/root", sender: "root", text: "Keep reading", age: 60)
        let reader = CodexReader(location: f.location)
        let overview = WatchModel(reader: reader)
        let detail = WatchModel(reader: reader)
        let start = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let task = try XCTUnwrap(start.tasks.first)
        XCTAssertTrue(task.hasEarlier)
        overview.accept(start)
        detail.accept(start)
        detail.selectTask(task)
        detail.inspector = try XCTUnwrap(detail.feed.group(containing: "board:root:anchor"))
        let projection = UUID().uuidString.lowercased()
        try f.exec(.state, "UPDATE threads SET rollout_path='/test/root_\(projection).jsonl' WHERE id='root'")
        // The new projection does not have a turn yet. Keep the actual old source.
        let pending = try await reader.snapshot(projectID: "store", now: Fixture.now)
        XCTAssertEqual(pending.tasks.first?.activities, task.activities)
        overview.accept(pending)
        detail.accept(pending)
        try f.turn(projection, age: -1)
        try f.item(projection, 8, "agentMessage", ["text": "After rotation"], age: -2)
        let rotated = try await reader.snapshot(projectID: "store", now: Fixture.now.addingTimeInterval(3))
        overview.accept(rotated)
        detail.accept(rotated)
        XCTAssertEqual(overview.unseen, ["root": 1])
        XCTAssertTrue(detail.feed.hasNew)
        XCTAssertEqual(detail.inspector?.first.text, "Keep reading")
        XCTAssertEqual(detail.feed.groups.compactMap(\.first.text), ["Keep reading"])
        detail.catchUp()
        XCTAssertEqual(detail.feed.groups.compactMap(\.first.text), ["After rotation", "Keep reading"])
    }

    func testReusedItemIDAcrossTurnsKeepsBothRowsEditsAndSelection() async throws {
        for withTurns in [true, false] {
            let f = try Fixture()
            try f.add("root", title: "Two turns")
            if withTurns {
                try f.exec(.history, """
                    ALTER TABLE thread_items ADD COLUMN turn_id TEXT;
                    CREATE UNIQUE INDEX turn_item ON thread_items(thread_id,turn_id,item_id);
                    """)
            }
            try f.turn("root", status: "completed", age: 100)
            try f.item("root", 2, "agentMessage", ["text": "First turn"], age: 95)
            if withTurns { try f.exec(.history, "UPDATE thread_items SET turn_id='t1'") }
            let reader = CodexReader(location: f.location)
            let model = WatchModel(reader: reader)
            let overview = WatchModel(reader: reader)
            let start = try await reader.snapshot(projectID: "store", now: Fixture.now)
            model.accept(start)
            overview.accept(start)
            model.selectTask(try XCTUnwrap(start.tasks.first))
            let anchor = try XCTUnwrap(model.feed.groups.first)
            model.inspector = anchor
            try f.turn("root", ordinal: 10, age: 5)
            try f.item("root", 11, "agentMessage", ["text": "Second turn"], age: 1)
            let turn = withTurns ? ",turn_id='t10'" : ""
            try f.exec(.history, "UPDATE thread_items SET item_id='i2'\(turn) WHERE rollout_ordinal=11")
            let next = try await reader.snapshot(projectID: "store", now: Fixture.now)
            XCTAssertEqual(next.tasks.first?.activities.compactMap(\.text), ["Second turn", "First turn"])
            XCTAssertEqual(Set(next.tasks.flatMap(\.activities).map(\.id)).count, 2)
            overview.accept(next)
            model.accept(next)
            XCTAssertEqual(overview.unseen["root"], 1)
            XCTAssertTrue(model.feed.hasNew)
            XCTAssertEqual(model.inspector?.first.text, "First turn")
            model.catchUp()
            try f.exec(.history, #"UPDATE thread_items SET item_json='{"text":"Corrected first"}' WHERE rollout_ordinal=2"#)
            model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
            XCTAssertEqual(model.inspector?.id, anchor.id)
            XCTAssertEqual(model.inspector?.first.text, "Corrected first")
            try f.exec(.history, "DELETE FROM thread_items WHERE rollout_ordinal=2")
            model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
            XCTAssertNil(model.inspector)
            XCTAssertEqual(model.feed.groups.compactMap(\.first.text), ["Second turn"])
        }
    }

    func testRotationReusingTheEntireItemKeyDoesNotRetargetTheInspector() async throws {
        for withTurns in [true, false] {
            let f = try Fixture()
            if withTurns {
                try f.exec(.history, "ALTER TABLE thread_items ADD COLUMN turn_id TEXT DEFAULT 't1'")
            }
            try f.add("root", title: "Example")
            try f.turn("root")
            try f.item("root", 2, "agentMessage", ["text": "Old projection"])
            let reader = CodexReader(location: f.location)
            let overview = WatchModel(reader: reader)
            let detail = WatchModel(reader: reader)
            let first = try await reader.snapshot(projectID: "store", now: Fixture.now)
            overview.accept(first)
            detail.accept(first)
            detail.selectTask(try XCTUnwrap(first.tasks.first))
            let original = try XCTUnwrap(detail.feed.groups.first)
            detail.inspector = original

            let projection = UUID().uuidString.lowercased()
            try f.exec(.state, "UPDATE threads SET rollout_path='/test/root_\(projection).jsonl' WHERE id='root'")
            try f.turn(projection)
            try f.item(projection, 2, "agentMessage", ["text": "Unrelated message"])
            let next = try await reader.snapshot(projectID: "store", now: Fixture.now)
            overview.accept(next)
            detail.accept(next)
            XCTAssertEqual(overview.unseen, ["root": 1])
            XCTAssertNil(detail.inspector)
            XCTAssertNotEqual(detail.feed.groups.first?.id, original.id)
            XCTAssertEqual(detail.feed.groups.compactMap(\.first.text), ["Unrelated message"])
        }
    }

    func testRestoredTaskBaselinesHistoricalMessagesButCountsConcurrentArrivals() async throws {
        let f = try Fixture()
        try f.add("current", title: "Selected")
        try f.add("old", title: "Restored task")
        try f.item("old", 1, "agentMessage", ["text": "Previous update"], age: 86_400)
        try f.post("old", task: "old", author: "/root", sender: "old", text: "Previous post", age: 86_399)
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='old'")
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: WatchSelection(project: "store"), now: Fixture.now)
        model.selectTask(try XCTUnwrap(model.tasks.first))
        try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='old'")
        try f.post("new", task: "old", author: "/root", sender: "old", text: "After restore", age: -1)
        await model.refresh(now: Fixture.now.addingTimeInterval(2))
        XCTAssertEqual(model.task?.id, "current")
        XCTAssertEqual(model.unseen, ["old": 1])
        let old = try XCTUnwrap(model.tasks.first { $0.id == "old" })
        XCTAssertEqual(old.activities.count, 3, "Previous messages stay readable")
        model.selectTask(old)
        model.selectAll()
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='old'")
        await model.refresh(now: Fixture.now.addingTimeInterval(3))
        try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='old'")
        await model.refresh(now: Fixture.now.addingTimeInterval(4))
        XCTAssertTrue(model.unseen.isEmpty)
        // A new task can have exactly the same timestamp as the last poll.
        try f.add("new", title: "New work")
        try f.item("new", 1, "agentMessage", ["text": "Just started"], age: -4)
        try f.item("old", 2, "agentMessage", ["text": "Later update"], age: -5)
        await model.refresh(now: Fixture.now.addingTimeInterval(6))
        XCTAssertEqual(model.unseen, ["old": 1, "new": 1])
    }

    func testTaskRestoredDuringPartialRefreshKeepsItsOriginalArrivalBoundary() async throws {
        let f = try Fixture()
        try f.add("current", title: "Active")
        try f.add("old", title: "Other")
        try f.item("old", 1, "agentMessage", ["text": "Old history"], age: 1_000)
        try f.post("old", task: "old", author: "/root", sender: "old", text: "Old board", age: 1_000)
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='old'")
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: WatchSelection(project: "store"), now: Fixture.now)
        // Even a successful poll with no visible changes advances the boundary.
        try f.item("old", 2, "agentMessage", ["text": "Still archived"], age: -1)
        await model.refresh(now: Fixture.now.addingTimeInterval(2))
        try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='old'")
        try f.item("old", 3, "agentMessage", ["text": "Arrived with restore"], age: -3)
        let journal = try f.markChanging(.history)
        await model.refresh(now: Fixture.now.addingTimeInterval(4))
        XCTAssertFalse(model.snapshot.historyIsCurrent)
        XCTAssertTrue(model.unseen.isEmpty, "An old board post isn't a new arrival")
        try FileManager.default.removeItem(at: journal)
        await model.refresh(now: Fixture.now.addingTimeInterval(5))
        XCTAssertTrue(model.snapshot.historyIsCurrent)
        XCTAssertEqual(model.unseen, ["old": 1], "Don't badge the backlog or miss the concurrent update")
        try f.item("old", 4, "agentMessage", ["text": "Delayed delivery"], age: 20)
        await model.refresh(now: Fixture.now.addingTimeInterval(6))
        XCTAssertEqual(model.unseen, ["old": 2], "After discovery, count by ID regardless of clock skew")
    }

    func testSidebarKeepsEachChildUnderItsParentAcrossStatusChanges() async throws {
        let f = try Fixture()
        try f.add("root", title: "Several branches")
        try f.add("qa", parent: "root", path: "/root/qa")
        try f.add("web", parent: "root", path: "/root/web")
        try f.add("browser", parent: "qa", path: "/root/qa/browser")
        try f.add("device", parent: "browser", path: "/root/qa/browser/device")
        try f.add("done", parent: "web", path: "/root/web/done")
        for id in ["root", "qa"] { try f.turn(id, status: "waitingOnUserInput") }
        for id in ["web", "browser", "device"] { try f.turn(id) }
        try f.turn("done", status: "completed")
        let reader = CodexReader(location: f.location)
        func team() async throws -> SidebarTeam {
            let snapshot = try await reader.snapshot(projectID: "store", now: Fixture.now)
            return SidebarTeam(try XCTUnwrap(snapshot.tasks.first).agents)
        }
        var rows = try await team()
        XCTAssertEqual(rows.current.map(\.id), ["root", "qa", "browser", "device", "web"])
        XCTAssertEqual(rows.current.map(\.indent), [0, 0, 1, 2, 0])
        XCTAssertEqual(rows.finished.map(\.id), ["done"])
        XCTAssertEqual(rows.finished.first?.indent, 0, "Do not indent beneath an unrelated finished branch")
        try f.turn("qa", status: "completed", ordinal: 2)
        rows = try await team()
        XCTAssertEqual(rows.current.map(\.id), ["root", "qa", "browser", "device", "web"])
        XCTAssertEqual(rows.finished.map(\.id), ["done"], "A visible ancestor is not listed twice")
        let model = WatchModel(reader: reader)
        await model.refresh(preferred: WatchSelection(project: "store", scope: .init(task: "root", agent: "qa")),
                            now: Fixture.now)
        XCTAssertEqual(model.agent?.id, "qa")
        XCTAssertTrue(model.expandedFinishedAgents.isEmpty, "A visible parent shouldn't expand an unrelated finished branch")
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='qa'")
        rows = try await team()
        XCTAssertEqual(rows.current.map(\.id), ["root", "web", "browser", "device"])
        XCTAssertEqual(rows.current.map(\.indent), [0, 0, 0, 1])
        XCTAssertEqual(rows.current.filter(\.parentArchived).map(\.id), ["browser"])
    }

    func testThreadIndexOutageStopsLiveStatus() async throws {
        let f = try Fixture()
        try f.add("task", title: "Live task")
        try f.turn("task")
        try f.item("task", 2, "agentMessage", ["text": "A readable update"])
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        model.selectTask(try XCTUnwrap(model.tasks.first))
        XCTAssertEqual(model.task?.activeCount, 1)
        _ = try f.markChanging(.state)
        let loop = Task { await model.observe(preferred: WatchSelection(project: "store"), seconds: 10) }
        defer { loop.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while model.error == nil && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNotNil(model.error)
        XCTAssertTrue(model.live.isEmpty)
        XCTAssertEqual(model.task?.activeCount, 0)
        XCTAssertEqual(model.task?.agents.first?.state, .unknown)
        XCTAssertEqual(model.feed.groups.first?.first.text, "A readable update")
    }

    func testIndexFallbackExpiresDoesNotReviveStaleIndicatorsAndRecoversSelection() async throws {
        let f = try Fixture()
        try f.add("task", title: "Deployment")
        try f.add("qa", parent: "task", path: "/root/qa")
        try f.turn("task", status: "waitingOnUserInput")
        try f.turn("qa")
        try f.item("qa", 2, "agentMessage", ["text": "Checking"])
        let model = WatchModel(reader: CodexReader(location: f.location))
        let saved = WatchSelection(project: "store", scope: WatchScope(task: "task", agent: "qa"))
        func refresh(_ seconds: Double) async {
            await model.refresh(preferred: saved, now: Fixture.now.addingTimeInterval(seconds))
        }
        await refresh(0)
        XCTAssertEqual(model.agent?.state, .active)
        model.inspector = try XCTUnwrap(model.feed.groups.first)
        let marker = try f.markChanging(.state)
        await refresh(2)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.lastRead, Fixture.now)
        XCTAssertEqual(model.task?.waitingCount, 0)
        XCTAssertEqual(model.agent?.state, .unknown)
        XCTAssertEqual(model.task?.statusLine, "Status unavailable")
        XCTAssertEqual(model.inspector?.first.text, "Checking")
        await refresh(31)
        XCTAssertEqual(model.inspector?.first.text, "Checking")
        await refresh(32)
        XCTAssertNil(model.task)
        XCTAssertNil(model.inspector)
        XCTAssertNil(model.selection)
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertTrue(model.feed.groups.isEmpty)
        XCTAssertNotNil(model.error)
        try FileManager.default.removeItem(at: marker)
        try f.turn("qa", status: "completed", ordinal: 3)
        await model.refresh(now: Fixture.now.addingTimeInterval(33))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.selection, saved)
        XCTAssertEqual(model.agent?.state, .finished)
        XCTAssertEqual(model.task?.waitingCount, 1)
        XCTAssertNil(model.inspector)
    }

    func testIndexFallbackRejectsMissingReplacedAndIncompatibleSourcesOrProjectSwitch() async throws {
        for failure in ["missing", "replaced", "incompatible", "other project", "history replaced"] {
            let f = try Fixture()
            try f.add("task", title: "Do not retain")
            try f.turn("task")
            try f.item("task", 2, "agentMessage", ["text": "Old project message"])
            f.close(.state)
            f.close(.history)
            let model = WatchModel(reader: CodexReader(location: f.location))
            await model.refresh(preferred: WatchSelection(project: "store"), now: Fixture.now)
            model.selectTask(try XCTUnwrap(model.tasks.first))
            model.inspector = try XCTUnwrap(model.feed.groups.first)
            switch failure {
            case "incompatible":
                let other = try Fixture(sources: [.state])
                try other.exec(.state, "ALTER TABLE threads RENAME TO old_threads")
                other.close(.state)
                try FileManager.default.moveItem(at: f.location.state, to: f.directory.appendingPathComponent("old"))
                try FileManager.default.copyItem(at: other.location.state, to: f.location.state)
            case "other project":
                model.chooseProject("other")
                _ = try f.markChanging(.state)
            default:
                let url = failure == "history replaced" ? f.location.history : f.location.state
                let previous = f.directory.appendingPathComponent("previous")
                try FileManager.default.moveItem(at: url, to: previous)
                if failure != "missing" {
                    try FileManager.default.copyItem(at: previous, to: url)
                    _ = try f.markChanging(.state)
                }
            }
            await model.refresh(now: Fixture.now.addingTimeInterval(1))
            XCTAssertNotNil(model.error, failure)
            XCTAssertTrue(model.tasks.isEmpty, failure)
            XCTAssertTrue(model.feed.groups.isEmpty, failure)
            XCTAssertNil(model.inspector, failure)
            XCTAssertNil(model.project, failure)
        }
    }

    func testSelectionRestoresOnceAndNeverFollowsNamesOrCrossesTasks() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        await model.refresh(preferred: WatchSelection(project: "store"), now: Fixture.now)
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        let agent = try XCTUnwrap(task.agents.first { $0.id == "findqa" })
        model.selectAgent(agent, in: task)
        let bookmark = try XCTUnwrap(model.selection)
        XCTAssertEqual(bookmark, WatchSelection(project: "store", scope: WatchScope(task: "find", agent: "findqa")))
        let reopened = WatchModel(reader: reader)
        await reopened.refresh(preferred: bookmark, now: Fixture.now)
        XCTAssertEqual(reopened.selection, bookmark)
        XCTAssertEqual(reopened.expanded, ["find"])
        XCTAssertFalse(reopened.feed.groups.isEmpty)
        reopened.selectAll()
        await reopened.refresh(preferred: bookmark, now: Fixture.now, force: true)
        XCTAssertEqual(reopened.selection, WatchSelection(project: "store"), "Do not replay on refresh")
        let otherTeam = WatchModel(reader: reader)
        await otherTeam.refresh(preferred: WatchSelection(project: "store", scope: WatchScope(task: "cart", agent: "findqa")),
                                now: Fixture.now)
        XCTAssertEqual(otherTeam.scope, WatchScope(task: "cart"))
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='findqa'")
        try f.add("replacement", parent: "find", path: "/root/qa")
        let missingAgent = WatchModel(reader: reader)
        await missingAgent.refresh(preferred: bookmark, now: Fixture.now)
        XCTAssertEqual(missingAgent.scope, WatchScope(task: "find"))
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='find'")
        let missingTask = WatchModel(reader: reader)
        await missingTask.refresh(preferred: bookmark, now: Fixture.now)
        XCTAssertEqual(missingTask.selection, WatchSelection(project: "store"))
        model.chooseProject("other")
        await model.refresh(preferred: bookmark, now: Fixture.now)
        XCTAssertEqual(model.selection, WatchSelection(project: "other"))
    }

    func testBackgroundBadgesCountReadableArrivalsAndClearOnlyOnVisitingThatTask() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        func refresh() async throws {
            model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        }
        try await refresh()
        XCTAssertTrue(model.unseen.isEmpty, "Initial history is not new")
        model.selectTask(try XCTUnwrap(model.tasks.first { $0.id == "cart" }))
        model.filterActivity(.result)
        model.search = "unrelated"
        try f.item("cart", 30, "agentMessage", ["text": "Already watching"])
        try f.item("find", 30, "agentMessage", ["text": "New update"])
        try f.item("findqa", 31, "agentMessage", ["text": "Final check", "phase": "final_answer"])
        try f.item("find", 32, "subAgentActivity", ["kind": "interacted", "agentThreadId": "findqa"])
        try f.item("find", 33, "subAgentActivity", ["kind": "started", "agentThreadId": "findindex"])
        try f.post("a", task: "find", author: "/root", sender: "find", text: "Board update")
        try f.post("b", task: "print", author: "/root", sender: "print", text: "Other post")
        try await refresh()
        XCTAssertEqual(model.unseen, ["find": 3, "print": 1])
        model.selectAll()
        model.hideEmptyMessages = false
        model.toggleDisclosure(try XCTUnwrap(model.tasks.first { $0.id == "find" }))
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"Edited"}' WHERE id IN ('a','s1')"#)
        try await refresh()
        XCTAssertEqual(model.unseen, ["find": 3, "print": 1], "Revisions are not new messages")
        try f.exec(.board, "DELETE FROM posts WHERE id='a'")
        try await refresh()
        XCTAssertEqual(model.unseen, ["find": 2, "print": 1])
        let find = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        model.selectAgent(try XCTUnwrap(find.agents.first { $0.id == "findqa" }), in: find)
        XCTAssertEqual(model.unseen, ["print": 1])
        model.selectTask(try XCTUnwrap(model.tasks.first { $0.id == "print" }))
        XCTAssertTrue(model.unseen.isEmpty)
        try f.add("new", title: "New work")
        try f.item("new", 4, "agentMessage", ["text": "Just started"])
        try f.item("find", 34, "agentMessage", ["text": "Another update"])
        try await refresh()
        XCTAssertEqual(model.unseen, ["new": 1, "find": 1])
        let reopened = WatchModel(reader: reader)
        await reopened.refresh(preferred: model.selection, now: Fixture.now)
        XCTAssertTrue(reopened.unseen.isEmpty, "Only the selected IDs persist, not unseen state")
    }

    func testUnseenBaselineSurvivesSourceOutagesPagingAndProjectSwitches() async throws {
        let f = try Fixture()
        try f.add("task", title: "One")
        try f.add("other", title: "Other", cwd: "/code/store-other")
        try f.item("task", 1, "agentMessage", ["text": "Older page"])
        try f.item("task", 6_000, "agentMessage", ["text": "Current page"])
        try f.post("p", task: "other", author: "/root", sender: "other", text: "Unrelated post")
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        let marker = try f.markChanging(.history)
        await model.refresh(preferred: WatchSelection(project: "store"), now: Fixture.now)
        try FileManager.default.removeItem(at: marker)
        try f.post("p", task: "task", author: "/root", sender: "task", text: "New board post")
        await model.refresh(now: Fixture.now)
        XCTAssertEqual(model.unseen, ["task": 1], "First history read should not hide a new post or badge old history")
        model.selectTask(try XCTUnwrap(model.tasks.first))
        model.earlier()
        model.selectAll()
        try f.item("task", 6_001, "agentMessage", ["text": "Concurrent arrival"])
        await model.refresh(now: Fixture.now)
        XCTAssertEqual(model.tasks.first?.activities.count, 4)
        XCTAssertEqual(model.unseen, ["task": 1], "Explicitly loading history does not create badges")
        model.chooseProject("other")
        await model.refresh(now: Fixture.now)
        XCTAssertTrue(model.unseen.isEmpty)
        model.chooseProject("store")
        await model.refresh(now: Fixture.now)
        XCTAssertEqual(model.unseen, ["task": 1])
        let busy = try f.markChanging(.history)
        await model.refresh(now: Fixture.now.addingTimeInterval(1))
        XCTAssertEqual(model.unseen, ["task": 1])
        await model.refresh(now: Fixture.now.addingTimeInterval(32))
        XCTAssertTrue(model.unseen.isEmpty)
        try FileManager.default.removeItem(at: busy)
        await model.refresh(now: Fixture.now.addingTimeInterval(33))
        XCTAssertEqual(model.unseen, ["task": 1], "Returning history should not count a second time")
    }

    func testFollowingParticipantsUsesLiveTaskIDsAndRevealsFinishedAgents() async throws {
        let f = try makeTeams()
        try f.post("unknown", task: "find", author: "/root/qa", sender: "missing", text: "Unverified")
        try f.turn("findindex", status: "completed", ordinal: 20)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        await model.refresh(preferred: WatchSelection(project: "store"), now: Fixture.now)
        let find = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        let cart = try XCTUnwrap(model.tasks.first { $0.id == "cart" })
        model.selectTask(find)
        let message = try XCTUnwrap(model.feed.group(containing: "board:find:s2"))
        model.filterActivity(.board)
        model.inspector = message
        let unverified = try XCTUnwrap(find.activities.first { $0.text == "Unverified" })
        model.follow(unverified.author, in: find.id)
        model.follow(message.first.author, in: cart.id)
        model.follow(try XCTUnwrap(cart.agents.first?.person), in: find.id)
        XCTAssertNil(model.agent)
        XCTAssertEqual(model.inspector?.id, message.id)
        model.follow(try XCTUnwrap(message.first.targets.first), in: find.id)
        XCTAssertEqual(model.scope, WatchScope(task: "find", agent: "findindex"))
        XCTAssertTrue(model.expandedFinishedAgents.contains("find"))
        XCTAssertNil(model.inspector)
        XCTAssertFalse(model.isFiltering)
        XCTAssertTrue(model.feed.groups.allSatisfy { $0.first.concerns("findindex") })
        model.follow(message.first.author, in: find.id)
        XCTAssertEqual(model.agent?.id, "findqa")
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='findindex'")
        await model.refresh(now: Fixture.now)
        model.follow(try XCTUnwrap(message.first.targets.first), in: find.id)
        XCTAssertEqual(model.agent?.id, "findqa", "A stale participant button cannot open a different feed")
    }

    func testNewTasksLeadTheirSectionsWithoutReorderingExistingTasks() async throws {
        let f = try Fixture()
        try f.add("live", title: "Existing")
        try f.turn("live", age: 20)
        try f.add("old", title: "Earlier")
        try f.turn("old", status: "completed", age: 120)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        func refresh() async throws {
            model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        }
        try await refresh()
        model.selectTask(try XCTUnwrap(model.live.first))
        try f.add("new", title: "New")
        try f.turn("new", age: 10)
        try f.add("newest", title: "Newest")
        try f.turn("newest", age: 5)
        try await refresh()
        XCTAssertEqual(model.live.map(\.id), ["newest", "new", "live"])
        try f.item("live", 2, "agentMessage", ["text": "Another update"])
        try await refresh()
        XCTAssertEqual(model.live.map(\.id), ["newest", "new", "live"])
        try f.turn("new", status: "completed", ordinal: 3, age: 6)
        try await refresh()
        XCTAssertEqual(model.finished.map(\.id), ["new", "old"])
        XCTAssertEqual(model.task?.id, "live")
    }

    func testMissingDiscussionAndChannelAreNotSharedIdentifiers() async throws {
        let f = try Fixture()
        try f.add("task", title: "Discussions")
        for id in ["one", "two", "three", "valid", "reply"] {
            try f.post(id, task: "task", author: "/root", sender: "task", topic: "valid", text: id)
        }
        try f.exec(.board, """
            UPDATE posts SET root=NULL,channel=NULL WHERE id='one';
            UPDATE posts SET root='',channel='' WHERE id='two';
            UPDATE posts SET root='  ',channel='  ' WHERE id='three';
            """)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first)
        model.selectTask(task)
        XCTAssertEqual(task.activities.count, 5)
        for event in task.activities {
            let related = model.relatedPosts(to: event, in: task)
            if event.text == "valid" || event.text == "reply" {
                XCTAssertEqual(related.count, 1)
                XCTAssertEqual(event.channel, "team")
            } else {
                XCTAssertNil(event.topicID)
                XCTAssertNil(event.channel)
                XCTAssertTrue(related.isEmpty)
            }
        }
    }

    func testInspectorTracksTheSelectedContactAcrossGroupSplitsAndMerges() async throws {
        let f = try Fixture()
        try f.add("task", title: "Contacts")
        try f.add("qa", parent: "task", path: "/root/qa")
        try f.item("task", 10, "subAgentActivity", ["kind": "interacted", "agentThreadId": "qa"], age: 100)
        try f.item("task", 11, "agentMessage", ["text": "Separator"], age: 50)
        try f.item("task", 12, "subAgentActivity", ["kind": "interacted", "agentThreadId": "qa"], age: 2)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first)
        model.selectTask(task)
        model.hideEmptyMessages = false
        model.filterActivity(.direct)
        let merged = try XCTUnwrap(ActivityGroup.grouped(model.activity(in: task, agent: nil).visible).first)
        XCTAssertEqual(merged.events.map(\.id), ["task:i12", "task:i10"])
        model.inspector = merged
        model.filterActivity(nil)
        XCTAssertEqual(model.feed.groups.map(\.id), ["task:i12", "task:i11", "task:i10"])
        XCTAssertEqual(model.inspector, model.feed.groups.first)
        XCTAssertEqual(model.inspector?.events.map(\.id), ["task:i12"])

        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).last)
        model.search = "QA"
        XCTAssertEqual(model.inspector, merged, "Highlight and inspect the same merged row")
        XCTAssertEqual(model.feed.groups, [merged])
        model.search = ""
        XCTAssertEqual(model.inspector?.id, "task:i10", "Remember the original selection after splitting")
        try f.exec(.history, "UPDATE thread_items SET item_json='{}' WHERE item_id='i11'")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.inspector, merged)
        try f.exec(.history, #"UPDATE thread_items SET item_json='{"text":"Restored"}' WHERE item_id='i11'"#)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.inspector?.events.map(\.id), ["task:i10"])
        model.search = "Restored"
        XCTAssertNil(model.inspector)
        model.search = ""
        XCTAssertNil(model.inspector, "Do not resurrect a selection after it was excluded")
    }

    func testOpenInspectorStillHoldsNewPostsAfterCompatibleFilterChange() async throws {
        let f = try Fixture()
        try f.add("task", title: "Board")
        try f.post("a", task: "task", author: "/root", sender: "task", text: "Original", age: 10)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first)
        model.selectTask(task)
        let row = try XCTUnwrap(ActivityGroup.grouped(task.activities).first)
        model.inspector = row
        let revision = model.scrollRevision
        model.filterActivity(.board)
        try f.post("b", task: "task", author: "/root", sender: "task", topic: "a", text: "New reply")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let updated = try XCTUnwrap(model.task)
        XCTAssertEqual(updated.activities.count, 2)
        XCTAssertEqual(model.inspector, row)
        XCTAssertTrue(model.feed.hasNew)
        XCTAssertEqual(model.feed.groups, [row])
        model.search = "Lead"
        model.hideEmptyMessages = false
        XCTAssertEqual(model.scrollRevision, revision)
        XCTAssertEqual(model.feed.groups, [row], "Compatible filters must not pull in a pending reply")
        XCTAssertTrue(model.relatedPosts(to: row.first, in: updated).isEmpty,
                      "A deferred post should not open from an inspector link before it has a visible row")
        model.catchUp()
        XCTAssertGreaterThan(model.scrollRevision, revision)
        XCTAssertFalse(model.feed.hasNew)
        XCTAssertEqual(model.feed.groups.map(\.id), ["board:task:b", "board:task:a"])
        XCTAssertEqual(model.inspector, row)
        XCTAssertEqual(model.relatedPosts(to: row.first, in: updated).map(\.id), ["board:task:b"])
        try f.post("c", task: "task", author: "/root", sender: "task", topic: "a", text: "Next reply")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertTrue(model.feed.hasNew, "Catch up once, then keep holding while details are open")
        XCTAssertEqual(model.feed.groups.count, 2)
        model.inspector = nil
        XCTAssertFalse(model.feed.hasNew)
        XCTAssertEqual(model.relatedPosts(to: row.first, in: updated).map(\.id), ["board:task:c", "board:task:b"])
    }

    func testPagingAddsEarlierRowsWithoutReleasingConcurrentArrivals() async throws {
        let f = try Fixture()
        try f.add("task", title: "Long history")
        try f.add("qa", parent: "task", path: "/root/qa")
        // Independent ordinals, and a board post older than either thread.
        try f.post("old", task: "task", author: "/root", sender: "task", text: "Oldest board post", age: 600)
        try f.item("task", 10, "agentMessage", ["text": "Earlier lead"], age: 500)
        try f.item("task", 2000, "agentMessage", ["text": "Reading"], age: 60)
        try f.item("qa", 7000, "agentMessage", ["text": "Earlier QA"], age: 400)
        try f.item("qa", 9000, "commandExecution", [:], age: 10)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        func refresh() async throws {
            model.accept(try await reader.snapshot(projectID: "store", pages: model.pages, now: Fixture.now))
        }
        try await refresh()
        model.selectTask(try XCTUnwrap(model.tasks.first))
        let reading = try XCTUnwrap(model.feed.groups.first)
        XCTAssertEqual(reading.id, "task:i2000")
        XCTAssertEqual(model.task?.hasEarlier, true)
        model.setAwayFromTop(true)
        model.inspector = reading
        try f.item("task", 2001, "agentMessage", ["text": "Pending update"], age: 3)
        try await refresh()
        XCTAssertTrue(model.feed.hasNew)
        let revision = model.scrollRevision
        model.earlier()
        XCTAssertTrue(model.moreInProgress)
        try f.post("new", task: "task", author: "/root", sender: "task", text: "Concurrent post")
        try await refresh()
        XCTAssertFalse(model.moreInProgress)
        XCTAssertEqual(model.task?.hasEarlier, false)
        XCTAssertEqual(model.task?.activities.count, 6)
        XCTAssertEqual(model.feed.groups.map(\.id), ["task:i2000", "qa:i7000", "task:i10", "board:task:old"])
        XCTAssertTrue(model.feed.hasNew)
        XCTAssertEqual(model.inspector, reading)
        XCTAssertEqual(model.scrollRevision, revision)
        model.inspector = nil
        try f.item("qa", 9001, "agentMessage", ["text": "Newest QA"], age: 0)
        try await refresh()
        XCTAssertEqual(model.feed.groups.count, 4, "Closing while scrolled down must not release arrivals")
        model.setAwayFromTop(false)
        XCTAssertFalse(model.feed.hasNew)
        XCTAssertEqual(model.feed.groups.count, 7)
        XCTAssertEqual(model.feed.groups.first?.id, "qa:i9001")
    }

    func testPagingAtTopKeepsHoldingWithAnInspectorOpen() async throws {
        let f = try Fixture()
        try f.add("task", title: "Short feed, long history")
        try f.item("task", 10, "agentMessage", ["text": "Earlier"], age: 500)
        try f.item("task", 2000, "agentMessage", ["text": "Reading"], age: 60)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        model.selectTask(try XCTUnwrap(model.tasks.first))
        model.inspector = try XCTUnwrap(model.feed.groups.first)
        model.earlier()
        model.accept(try await reader.snapshot(projectID: "store", pages: model.pages, now: Fixture.now))
        XCTAssertEqual(model.feed.groups.count, 2)
        try f.item("task", 2001, "agentMessage", ["text": "Fresh"])
        model.accept(try await reader.snapshot(projectID: "store", pages: model.pages, now: Fixture.now))
        XCTAssertEqual(model.feed.groups.map(\.id), ["task:i2000", "task:i10"])
        XCTAssertTrue(model.feed.hasNew)
        model.selectAll()
        XCTAssertNil(model.inspector)
        XCTAssertTrue(model.feed.groups.isEmpty)
        model.selectTask(try XCTUnwrap(model.tasks.first))
        XCTAssertEqual(model.feed.groups.count, 3)
        XCTAssertFalse(model.feed.hasNew)
    }

    func testTemporarySourceFailuresKeepDetailsAndReconcileOnRecovery() async throws {
        let f = try Fixture()
        try f.add("task", title: "Transient refresh")
        try f.turn("task")
        try f.item("task", 2, "agentMessage", ["text": "Original update"], age: 10)
        try f.post("a", task: "task", author: "/root", sender: "task", text: "Original post")
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        func refresh(_ seconds: TimeInterval) async throws {
            model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now.addingTimeInterval(seconds)))
        }
        try await refresh(0)
        let task = try XCTUnwrap(model.tasks.first)
        model.selectTask(task)
        XCTAssertEqual(task.agents.first?.state, .active)
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).first)
        let boardMarker = try f.markChanging(.board)
        try f.item("task", 3, "agentMessage", ["text": "New update"])
        try await refresh(1)
        XCTAssertEqual(model.inspector?.first.text, "Original post")
        XCTAssertEqual(model.task?.activities.count, 3, "History should continue to update")
        XCTAssertTrue(model.snapshot.notices.contains { $0.contains("Message board") && $0.contains("last") })
        try await refresh(2)
        XCTAssertEqual(model.inspector?.first.text, "Original post")
        try FileManager.default.removeItem(at: boardMarker)
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"Corrected post"}'"#)
        try await refresh(3)
        XCTAssertEqual(model.inspector?.first.text, "Corrected post")
        XCTAssertTrue(model.snapshot.notices.isEmpty)

        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).last)
        let historyMarker = try f.markChanging(.history)
        try f.exec(.board, "INSERT INTO deleted_boards VALUES('task')")
        try await refresh(4)
        XCTAssertEqual(model.inspector?.first.text, "Original update")
        XCTAssertEqual(model.task?.agents.first?.state, .unknown, "Cached history is not a live status signal")
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["New update", "Original update"])
        XCTAssertTrue(model.snapshot.notices.contains { $0.contains("Turn history") && $0.contains("last") })
        try FileManager.default.removeItem(at: historyMarker)
        try f.exec(.history, "DELETE FROM thread_items WHERE item_id='i2'")
        try await refresh(5)
        XCTAssertNil(model.inspector, "A confirmed withdrawal must still dismiss the inspector")
        XCTAssertEqual(model.task?.agents.first?.state, .active)
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["New update"])
        XCTAssertTrue(model.snapshot.notices.isEmpty)
    }

    func testHeldFeedReconcilesWithdrawalsAndRestorationsWhileDeferringNewPosts() async throws {
        let f = try Fixture()
        try f.add("a", title: "Reading older posts")
        for n in 1...3 {
            try f.post("p\(n)", task: "a", author: "/root", sender: "a", text: "Post \(n)")
        }
        let reader = CodexReader(location: f.location)
        func latest() async throws -> [Activity] {
            let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
            return try XCTUnwrap(data.tasks.first).activities
        }
        let held = HeldFeed(try await latest())
        try f.exec(.board, "UPDATE posts SET payload='{}' WHERE id='p2'")
        let withdrawn = try await latest()
        XCTAssertEqual(held.rows(in: withdrawn)?.compactMap(\.text), ["Post 3", "Post 1"])
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"Restored"}' WHERE id='p2'"#)
        try f.post("p4", task: "a", author: "/root", sender: "a", text: "New arrival")
        let restored = try await latest()
        XCTAssertEqual(held.rows(in: restored)?.compactMap(\.text), ["Post 3", "Restored", "Post 1"])
        XCTAssertEqual(restored.first?.text, "New arrival")
        try f.exec(.board, "DELETE FROM posts WHERE id!='p4'")
        let replaced = try await latest()
        XCTAssertNil(held.rows(in: replaced), "Release the hold when none of the original rows remain")
    }

    func testDeletingNewestItemKeepsAlreadyLoadedRowsAndInspector() async throws {
        let f = try Fixture()
        try f.add("a", title: "Growing task")
        try f.turn("a")
        for n in [600, 2000] {
            try f.item("a", n, "agentMessage", ["text": "Message \(n)"])
        }
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first)
        model.selectTask(task)
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).last)
        XCTAssertEqual(model.inspector?.first.text, "Message 600")
        for n in [4999, 5000] {
            try f.item("a", n, "agentMessage", ["text": "Message \(n)"])
        }
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.task?.activities.count, 4)
        try f.exec(.history, "DELETE FROM thread_items WHERE rollout_ordinal=5000")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["Message 4999", "Message 2000", "Message 600"])
        XCTAssertEqual(model.inspector?.first.text, "Message 600")
    }

    func testDisappearingFolderClearsDetailsButKeepsTheSelectedProject() async throws {
        let f = try Fixture()
        try f.add("scratch", title: "Scratch", cwd: "/code/scratch")
        try f.add("unrelated", title: "Other")
        try f.post("x", task: "scratch", author: "/root", sender: "scratch", text: "Scratch message")
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        let selection = "folder:/code/scratch"
        model.accept(try await reader.snapshot(projectID: selection, now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first)
        model.selectTask(task)
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).first)
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='scratch'")
        model.accept(try await reader.snapshot(projectID: model.snapshot.projectID, now: Fixture.now))
        XCTAssertEqual(model.snapshot.projectID, selection)
        XCTAssertNil(model.project)
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertNil(model.scope.task)
        XCTAssertNil(model.inspector)
        XCTAssertTrue(model.snapshot.projects.contains { $0.id == "store" })
        try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='scratch'")
        model.accept(try await reader.snapshot(projectID: model.snapshot.projectID, now: Fixture.now))
        XCTAssertEqual(model.project?.id, selection)
        XCTAssertEqual(model.tasks.map(\.id), ["scratch"])
        XCTAssertEqual(model.task?.id, "scratch", "Restore the same selection when its project reappears")
        XCTAssertNil(model.inspector)
        XCTAssertTrue(model.snapshot.notices.isEmpty)
    }

    func testInspectorDoesNotRetainEditedOrWithdrawnMessages() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        model.selectTask(task)
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).first)
        try f.exec(.board, #"UPDATE posts SET payload='{"text":"Corrected board post"}' WHERE id='s2'"#)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.inspector?.first.text, "Corrected board post")
        XCTAssertEqual(model.inspector?.first.summary, "Corrected board post")
        XCTAssertFalse(try XCTUnwrap(model.task).matches("second lookup"))
        let update = try XCTUnwrap(model.task?.activities.first { $0.kind == .progress })
        model.inspector = ActivityGroup.grouped([update]).first
        try f.item("find", 20, "agentMessage", ["phase": "commentary", "text": "Current status"])
        try f.exec(.history, "DELETE FROM thread_items WHERE thread_id='find' AND item_id='i3'")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertNil(model.inspector)
        XCTAssertFalse(try XCTUnwrap(model.task).matches("Mobile results still"))
        XCTAssertEqual(model.task?.id, "find")
    }

    func testTitlePreferenceSwitchesWithoutChangingMessagesOrLosingSelection() async throws {
        let fixture = try Fixture()
        let title = "Check staging password=EXAMPLE_ONLY"
        try fixture.add("task", title: title)
        try fixture.turn("task")
        try fixture.post("p", task: "task", author: "/root", sender: "task", text: title)
        try fixture.item("task", 5, "agentMessage", ["text": title, "phase": "commentary"])
        let reader = CodexReader(location: fixture.location)
        let model = WatchModel(reader: reader)
        XCTAssertTrue(model.redactTaskTitles)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first)
        XCTAssertEqual(task.title, "Check staging [redacted]")
        XCTAssertNil(task.titleValue.unmasked)
        model.selectTask(task)
        model.inspector = ActivityGroup.grouped(task.activities).first
        let refresh = model.refreshID
        model.redactTaskTitles = false
        XCTAssertGreaterThan(model.refreshID, refresh)
        // No file changes, forced refresh, or clock advance: the preference
        // alone must be sufficient to bypass the normal snapshot cache.
        let revealed = try await reader.snapshot(projectID: "store", now: Fixture.now,
                                                 redactTaskTitles: model.redactTaskTitles)
        model.accept(revealed)
        XCTAssertEqual(model.task?.title, title)
        XCTAssertEqual(model.task?.activities.compactMap(\.text), Array(repeating: "Check staging [redacted]", count: 2))
        model.redactTaskTitles = true
        // Even if the next read fails, the previous title is already protected.
        XCTAssertEqual(model.task?.title, "Check staging [redacted]")
        XCTAssertFalse(model.tasks.contains { $0.matches("EXAMPLE_ONLY") })
        XCTAssertNotNil(model.inspector)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.task?.title, "Check staging [redacted]")
        XCTAssertNil(model.task?.titleValue.unmasked)
        XCTAssertEqual(model.scope.task, "task")
    }

    func testSidebarShowsLocalLastActivityToTheSecondAndDatesOlderRows() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 3600))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 10)))
        let recent = now.addingTimeInterval(-56)
        XCTAssertEqual(AgentTimestamp.label(recent, now: now, calendar: calendar), "09:59:04")
        let previous = AgentTimestamp.label(now.addingTimeInterval(-86400), now: now, calendar: calendar)
        XCTAssertFalse(previous.contains(":"))
        XCTAssertFalse(previous.isEmpty)
    }

    private func makeTeams() throws -> Fixture {
        let f = try Fixture()
        for (id, title, roles) in [
            ("cart", "Duplicate orders", ["api", "qa", "web"]),
            ("find", "Search speed", ["index", "qa"]),
            ("print", "Invoice PDFs", ["pdf", "qa"])
        ] {
            try f.add(id, title: title)
            try f.turn(id, status: id == "cart" ? "inProgress" : "completed", age: 210)
            for agent in roles {
                try f.add(id + agent, parent: id, path: "/root/" + agent)
                try f.turn(id + agent, age: 180)
            }
        }
        try f.item("cart", 11, "collabAgentToolCall", ["tool":"wait", "status":"inProgress"], age: 115)
        try f.item("cart", 10, "agentMessage", ["text":"Double taps are fixed, but a slow connection can still create two orders.", "phase":"commentary"], age: 120)
        try f.item("find", 3, "agentMessage", ["text":"Search is faster on desktop. Mobile results still take over a second.", "phase":"commentary"], age: 190)
        try f.item("print", 3, "agentMessage", ["text":"Long addresses push the total onto a second page. A layout fix is in review.", "phase":"commentary"], age: 205)
        try f.post("c", task: "cart", author: "/root/qa", sender: "cartqa", targets: ["/root/api"], text: "Why did the retry use a new order ID?", age: 2)
        try f.post("p", task: "print", author: "/root/qa", sender: "printqa", targets: ["/root/pdf"], text: "The total still wraps on A4.", age: 125)
        try f.post("s1", task: "find", author: "/root/index", sender: "findindex", targets: ["/root/qa"], text: "Please compare the same query on desktop and mobile.", age: 112)
        try f.post("s2", task: "find", author: "/root/qa", sender: "findqa", targets: ["/root/index"], text: """
        I ran the same search on desktop and mobile. Desktop took 310 ms. Mobile took 1.2 seconds.

        The mobile trace shows two lookups for the same product IDs. Desktop only does one.

        Can we skip the second lookup on mobile? I can rerun the test once that changes.
        """, age: 55)
        try f.item("findindex", 5, "agentMessage", ["text":"Desktop search dropped from 840 ms to 310 ms.", "phase":"final_answer"], age: 250)
        for n in 0...2 {
            try f.item(n == 1 ? "findqa" : "findindex", n+9, "subAgentActivity",
                       ["kind":"interacted", "agentThreadId": n == 1 ? "findindex" : "findqa"], age: Int64(140+n))
        }
        try f.exec(.state, """
            UPDATE threads SET agent_role = CASE id WHEN 'cartqa' THEN 'Slow networks' WHEN 'cartweb' THEN 'Double taps'
              WHEN 'cartapi' THEN 'Handling retries' WHEN 'findqa' THEN 'Measuring latency' WHEN 'findindex' THEN 'Query tuning'
              WHEN 'printpdf' THEN 'Page layout' WHEN 'printqa' THEN 'Print checks' END
            """)
        return f
    }

    func testProjectTaskAgentInspectorAndFilters() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let data = try await reader.snapshot(projectID: "store", now: Fixture.now)
        let model = WatchModel(reader: reader)
        model.accept(data)
        XCTAssertEqual(model.live.count, 3)
        XCTAssertEqual(model.live.reduce(0) { $0 + $1.activeCount }, 7)
        XCTAssertEqual(model.live.reduce(0) { $0 + $1.waitingCount }, 1)
        XCTAssertEqual(model.expanded.count, 3)
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        XCTAssertEqual(task.summary, "Search is faster on desktop. Mobile results still take over a second.")
        XCTAssertEqual(task.activities.first?.route, "QA → Index")
        model.selectTask(task)
        XCTAssertEqual(model.expanded, ["find"])
        let agent = try XCTUnwrap(task.agents.first { $0.id == "findqa" })
        XCTAssertEqual(agent.focus, "Measuring latency")
        XCTAssertEqual(agent.lastActive, Fixture.now.addingTimeInterval(-55))
        model.selectAgent(agent, in: task)
        let rows = task.feed(for: model.scope.agent, search: "")
        XCTAssertEqual(ActivityGroup.grouped(rows).count, 3)
        XCTAssertEqual(task.feed(for: agent.id, kinds: [.board], search: "second lookup").count, 1)
        XCTAssertEqual(task.feed(for: agent.id, search: "wraps").count, 0)
        XCTAssertTrue(model.hideEmptyMessages)
        XCTAssertFalse(model.isFiltering)
        XCTAssertEqual(model.activity(in: task, agent: agent).visible.count, 2)
        XCTAssertEqual(model.activity(in: task, agent: agent).emptyCount, 3)
        model.filterActivity(.direct)
        XCTAssertTrue(model.activity(in: task, agent: agent).visible.isEmpty)
        model.hideEmptyMessages = false
        XCTAssertEqual(model.activity(in: task, agent: agent).visible.count, 3)
        model.clearFilters()
        XCTAssertFalse(model.hideEmptyMessages)
        model.inspector = ActivityGroup.grouped(rows).first
        XCTAssertTrue(model.inspector?.first.text?.contains("1.2 seconds") == true)
        try f.post("s3", task: "find", author: "/root/index", sender: "findindex", targets: ["/root/qa"],
                   text: "Retesting now.")
        let next = try await reader.snapshot(projectID: "store", now: Fixture.now)
        model.accept(next)
        XCTAssertEqual(model.scope, WatchScope(task: "find", agent: "findqa"))
        XCTAssertEqual(model.inspector?.id, "board:find:s2")
        XCTAssertEqual(model.task?.activities.first?.text, "Retesting now.")
        XCTAssertEqual(model.task?.agents.first { $0.id == "findindex" }?.lastActive, Fixture.now)
        XCTAssertEqual(model.agent?.lastActive, agent.lastActive, "Receiving a notification is not agent activity.")
        model.back()
        XCTAssertNil(model.inspector)
        model.back()
        XCTAssertNil(model.agent)
        XCTAssertEqual(model.task?.id, "find")
        model.back()
        XCTAssertNil(model.task)
        model.selectAgent(agent, in: task)
        model.chooseProject("other")
        XCTAssertTrue(model.tasks.isEmpty)
        XCTAssertNil(model.agent)
        XCTAssertNil(model.inspector)
    }

    func testMessageTypesCombineAndResetWithoutClearingSearchOrVisibility() async throws {
        let f = try makeTeams()
        try f.item("find", 14, "subAgentActivity", ["kind": "started", "agentThreadId": "findqa"], age: 160)
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        model.selectTask(task)
        func visible() -> [EventKind] { model.activity(in: task, agent: nil).visible.map(\.kind) }
        XCTAssertEqual(visible(), [.board, .board, .progress, .result])
        model.filterActivity(.progress)
        XCTAssertEqual(visible(), [.progress])
        model.filterActivity(.result)
        XCTAssertEqual(visible(), [.progress, .result])
        model.showOriginals = true
        model.search = "desktop"
        XCTAssertEqual(visible(), [.progress, .result])
        model.filterActivity(.progress)
        XCTAssertEqual(visible(), [.result])
        model.filterActivity(nil)
        XCTAssertEqual(model.search, "desktop")
        XCTAssertEqual(visible(), [.board, .board, .progress, .result])
        model.search = ""
        model.filterActivity(.assignment)
        model.filterActivity(.direct)
        XCTAssertEqual(model.activity(in: task, agent: nil).emptyCount, 4)
        XCTAssertTrue(visible().isEmpty)
        model.hideEmptyMessages = false
        XCTAssertEqual(visible(), [.direct, .direct, .direct, .assignment])
        model.filterActivity(.direct)
        XCTAssertEqual(visible(), [.assignment])
        model.filterActivity(.assignment)
        XCTAssertFalse(model.isFiltering)
        XCTAssertEqual(visible(), task.activities.map(\.kind))
        XCTAssertTrue(model.showOriginals)
        XCTAssertFalse(model.hideEmptyMessages)
    }

    func testAgentTypeFilterSurvivesLiveChangesAndDropsExcludedDetails() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        let index = try XCTUnwrap(task.agents.first { $0.id == "findindex" })
        model.selectAgent(index, in: task)
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).first)
        model.filterActivity(.result)
        XCTAssertNil(model.inspector)
        model.filterActivity(.progress)
        let replies = model.activity(in: task, agent: index).visible
        XCTAssertEqual(replies.map(\.kind), [.result], "Lead's unrelated update should be excluded")
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(replies).first)
        model.filterActivity(.result)
        XCTAssertNil(model.inspector)
        try f.item("findindex", 21, "agentMessage", ["text": "Rechecking.", "phase": "commentary"])
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let refreshed = try XCTUnwrap(model.task)
        let visible = model.activity(in: refreshed, agent: model.agent).visible
        XCTAssertEqual(visible.map(\.kind), [.progress])
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(visible).first)
        try f.exec(.history, """
            UPDATE thread_items SET item_json='{"text":"Done.","phase":"final_answer"}',updated_at_ordinal=101
            WHERE thread_id='findindex' AND item_id='i21'
            """)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertNil(model.inspector)
        XCTAssertTrue(model.activity(in: try XCTUnwrap(model.task), agent: model.agent).visible.isEmpty)
        model.back()
        XCTAssertFalse(model.isFiltering)
        XCTAssertEqual(model.agent?.id, index.id)
        XCTAssertEqual(model.activity(in: try XCTUnwrap(model.task), agent: model.agent).visible.map(\.kind),
                       [.result, .board, .board, .result])
    }

    func testDiscussionLinksRespectActiveFiltersAndStayOpenOnRefresh() async throws {
        let f = try makeTeams()
        try f.post("outside", task: "find", author: "/root", sender: "find", topic: "s1", text: "Mobile update")
        try f.post("different", task: "find", author: "/root/qa", sender: "findqa", topic: "s1", text: "Desktop figures")
        try f.post("inside", task: "find", author: "/root/qa", sender: "findqa", topic: "s1", text: "Mobile figures")
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        let anchor = try XCTUnwrap(task.activities.first { $0.id == "board:find:s1" })
        model.selectAgent(try XCTUnwrap(task.agents.first { $0.id == "findqa" }), in: task)
        model.search = "mobile"
        model.filterActivity(.board)
        let links = model.relatedPosts(to: anchor, in: task)
        XCTAssertEqual(links.map(\.id), ["board:find:inside"])
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(links).first)
        try f.post("new", task: "find", author: "/root", sender: "find", text: "Unrelated append")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.inspector?.id, "board:find:inside")
        model.filterActivity(.result)
        model.filterActivity(.board)
        XCTAssertNil(model.inspector)
        XCTAssertTrue(model.relatedPosts(to: anchor, in: task).isEmpty)
    }

    func testHideEmptyIsOnByDefaultAndNeverDropsTheUnderlyingContacts() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        model.selectTask(task)
        XCTAssertTrue(model.hideEmptyMessages)
        let filtered = model.activity(in: task, agent: nil)
        XCTAssertEqual(filtered.emptyCount, 3)
        XCTAssertTrue(filtered.visible.allSatisfy { $0.text != nil })
        XCTAssertEqual(filtered.visible.count, 4)
        model.hideEmptyMessages = false
        let all = model.activity(in: task, agent: nil)
        XCTAssertEqual(all.visible.count, 7)
        let group = try XCTUnwrap(ActivityGroup.grouped(all.visible).first(where: { $0.first.isPrivate }))
        XCTAssertEqual(group.events.count, 3)
        model.inspector = group
        model.hideEmptyMessages = true
        XCTAssertNil(model.inspector)
        model.selectAll()
        model.selectTask(task)
        XCTAssertTrue(model.hideEmptyMessages)
        model.hideEmptyMessages = false
        XCTAssertEqual(model.activity(in: task, agent: nil).visible, all.visible)
    }

    func testInspectorDropsDeletedBoardsAndRefreshesCorrectedText() async throws {
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        model.selectTask(task)
        model.inspector = try XCTUnwrap(ActivityGroup.grouped(task.activities).first)
        try f.exec(.board, "INSERT INTO deleted_boards VALUES('find')")
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertNil(model.inspector)
        XCTAssertEqual(model.scope.task, "find")
        let first = try XCTUnwrap(model.task?.activities.first { $0.kind == .progress })
        model.inspector = ActivityGroup.grouped([first]).first
        try f.exec(.history, """
            UPDATE thread_items SET item_json='{"text":"Revised status","phase":"commentary"}',updated_at_ordinal=200
            WHERE thread_id='find' AND item_id='i3'
            """)
        model.accept(try await reader.snapshot(projectID: "store", now: Fixture.now))
        XCTAssertEqual(model.inspector?.first.text, "Revised status")
    }

    /// Optional, local render check. Only the generated fixture can enter a screenshot.
    func testRenderFixture() async throws {
        guard let path = ProcessInfo.processInfo.environment["AGENT_WATCH_RENDER"] else {
            throw XCTSkip("Set AGENT_WATCH_RENDER to a local output folder to capture UI previews.")
        }
        let f = try makeTeams()
        let reader = CodexReader(location: f.location)
        let model = WatchModel(reader: reader)
        // Only for screenshots, put fictional activity on today's date to
        // exercise the live time column as well as the older date labels.
        let now = Date.now
        let shift = Int64(now.timeIntervalSince1970) - Fixture.time
        try f.exec(.history, """
            UPDATE thread_turns SET started_at=started_at+\(shift), completed_at=completed_at+\(shift);
            UPDATE thread_items SET created_at_ms=created_at_ms+\(shift * 1000);
            """)
        try f.exec(.board, "UPDATE posts SET timestamp=timestamp+\(shift * 1_000_000)")
        model.accept(try await reader.snapshot(projectID: "store", now: now))
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1130, height: 750),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: ViewerContents(model: model, refreshSeconds: .constant(2)))
        window.contentView = view
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }

        // Check the actual rendered status marks, not just the model: a
        // recycled lazy sidebar row can keep drawing a previous task value.
        func sidebarHasActiveDot(_ rep: NSBitmapImageRep) -> Bool {
            // The fixture's only green sidebar elements are active dots.
            // Compare channels, not absolute RGB values tied to the display profile.
            for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: rep.pixelsWide / 5, by: 3) {
                    if let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       pixel.greenComponent > max(pixel.redComponent, pixel.blueComponent) + 0.2 { return true }
                }
            }
            return false
        }

        @discardableResult
        func capture(_ name: String, width: Int, height: Int, dark: Bool = false) async throws -> NSBitmapImageRep {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(NSSize(width: width, height: height))
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(220))
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(image.count, 20_000)
            try image.write(to: directory.appendingPathComponent(name + ".png"))
            return rep
        }
        try await capture("overview", width: 1130, height: 750)
        let task = try XCTUnwrap(model.tasks.first { $0.id == "find" })
        model.selectTask(task)
        try f.item("cart", 12, "agentMessage", ["text": "Retry verified."], age: -shift)
        try f.item("cartqa", 13, "agentMessage", ["text": "Checks passed.", "phase": "final_answer"], age: -shift)
        try f.post("p2", task: "print", author: "/root/pdf", sender: "printpdf", text: "Print layout ready.", age: -shift)
        model.accept(try await reader.snapshot(projectID: "store", now: now))
        XCTAssertEqual(model.unseen, ["cart": 2, "print": 1])
        try await capture("task", width: 1130, height: 750)
        try await capture("task-dark", width: 1440, height: 800, dark: true)
        model.filterActivity(.progress)
        model.filterActivity(.result)
        try await capture("updates-results", width: 1440, height: 800, dark: true)
        try await capture("updates-results-small", width: 850, height: 550)
        model.filterActivity(nil)
        model.filterActivity(.direct)
        try await capture("contacts-hidden", width: 1130, height: 750)
        model.filterActivity(nil)
        model.hideEmptyMessages = false
        try await capture("task-all", width: 1130, height: 750)
        let qa = try XCTUnwrap(task.agents.first { $0.id == "findqa" })
        model.selectAgent(qa, in: task)
        model.inspector = ActivityGroup.grouped(task.activities).first
        try await capture("inspector", width: 1300, height: 745)
        try await capture("inspector-compact", width: 1135, height: 650, dark: true)
        try await capture("narrow", width: 860, height: 575, dark: true)
        try f.item("findindex", 21, "collabAgentToolCall",
                   ["tool": "sendMessage", "status": "completed", "receiverThreadIds": ["findqa", "former"]],
                   age: -shift)
        model.accept(try await reader.snapshot(projectID: "store", now: now))
        XCTAssertTrue(model.feed.hasNew)
        try await capture("inspector-pending", width: 1135, height: 650, dark: true)
        model.catchUp()
        model.filterActivity(.direct)
        model.inspector = try XCTUnwrap(model.feed.groups.first)
        XCTAssertEqual(model.inspector?.first.targets.count, 2)
        let marker = try f.markChanging(.history)
        model.accept(try await reader.snapshot(projectID: "store", now: now))
        XCTAssertEqual(model.inspector?.first.targets.count, 2)
        let partial = try await capture("contact-partial", width: 1300, height: 745)
        XCTAssertEqual(model.tasks.first { $0.id == "cart" }?.statusLine, "Status unavailable")
        XCTAssertEqual(model.agent?.state, .unknown)
        XCTAssertFalse(sidebarHasActiveDot(partial), "An unconfirmed team must not show green activity dots")
        try FileManager.default.removeItem(at: marker)
        model.accept(try await reader.snapshot(projectID: "store", now: now))
        let recovered = try await capture("contact-recovered", width: 1300, height: 745)
        XCTAssertEqual(model.tasks.first { $0.id == "cart" }?.statusLine, "3 active · 1 waiting")
        XCTAssertEqual(model.agent?.state, .active)
        XCTAssertTrue(sidebarHasActiveDot(recovered))
        let unavailable = try f.markChanging(.state)
        await model.refresh(now: now.addingTimeInterval(1))
        let offline = try await capture("index-offline", width: 1300, height: 745, dark: true)
        XCTAssertNotNil(model.error)
        XCTAssertFalse(sidebarHasActiveDot(offline), "An index outage must not leave green dots")
        XCTAssertTrue(model.live.isEmpty)
        try FileManager.default.removeItem(at: unavailable)
        await model.refresh(now: now.addingTimeInterval(2))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.agent?.state, .active)
        model.back()
        model.selectAll()
        try await capture("small-overview", width: 850, height: 550)
        try f.add("browser", parent: "cartqa", path: "/root/qa/browser")
        try f.add("device", parent: "browser", path: "/root/qa/browser/device")
        try f.turn("browser", age: -shift)
        try f.turn("device", age: -shift)
        try f.turn("cartqa", status: "waitingOnUserInput", ordinal: 21, age: -shift)
        await model.refresh(now: now.addingTimeInterval(3))
        model.selectTask(try XCTUnwrap(model.tasks.first { $0.id == "cart" }))
        try await capture("nested-team", width: 1130, height: 750)
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='cartqa'")
        await model.refresh(now: now.addingTimeInterval(4))
        try await capture("archive-gap", width: 1130, height: 750, dark: true)
        model.accept(try await reader.snapshot(projectID: "missing", now: now))
        try await capture("project-unavailable", width: 970, height: 620, dark: true)
    }
}
