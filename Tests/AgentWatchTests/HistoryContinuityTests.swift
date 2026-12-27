import XCTest
@testable import AgentWatchCore
@testable import AgentWatchUI

@MainActor
final class HistoryContinuityTests: XCTestCase {
    private let start = Fixture.now
    private let selected = WatchSelection(project: "store", scope: WatchScope(task: "task"))

    func testPagingAcrossRotationKeepsCurrentStatusAndDefersNewArrivals() async throws {
        let f = try Fixture()
        let projection = UUID().uuidString.lowercased()
        try f.add("task", title: "Long conversation", rollout: "task_\(projection).jsonl")
        try f.add("other", title: "Separate", cwd: "/code/store-other")
        try f.turn("task", status: "completed", age: 8_000)
        try f.item("task", 2, "agentMessage", ["text": "First reply"], age: 7_999)
        try f.item("task", 9_000, "agentMessage", ["text": "Before rotation"], age: 200)
        try f.item("task", 9_001, "collabAgentToolCall", ["tool": "wait", "status": "inProgress"], age: 150)
        try f.item("task", 9_002, "userMessage", ["text": "Private prompt"], age: 120)
        try f.item("other", 9_003, "agentMessage", ["text": "Different project"])
        try f.turn(projection)
        try f.item(projection, 2, "agentMessage", ["text": "Current reply"], age: 10)
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: selected, now: start)
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["Current reply"])
        XCTAssertEqual(model.task?.hasEarlier, true)
        let reading = try XCTUnwrap(model.feed.groups.first)
        model.inspector = reading
        model.earlier()
        try f.post("new", task: "task", author: "/root", sender: "task", text: "New post")
        await model.refresh(now: start.addingTimeInterval(1))
        XCTAssertEqual(model.feed.groups.compactMap(\.first.text), ["Current reply", "Before rotation"])
        XCTAssertTrue(model.feed.hasNew)
        XCTAssertEqual(model.task?.hasEarlier, true)
        model.earlier()
        await model.refresh(now: start.addingTimeInterval(2))
        XCTAssertEqual(model.task?.hasEarlier, false)
        XCTAssertEqual(model.feed.groups.compactMap(\.first.text), ["Current reply", "Before rotation", "First reply"])
        XCTAssertEqual(model.inspector, reading)
        XCTAssertEqual(model.task?.agents.first?.state, .active)
        XCTAssertEqual(model.task?.agents.first?.focus, "New post")
        XCTAssertEqual(Set(model.feed.groups.map(\.id)).count, 3, "Ordinals are local to each projection")

        try f.exec(.history, #"UPDATE thread_items SET item_json='{"text":"Edited"}' WHERE thread_id='task' AND item_id='i2'"#)
        try f.exec(.history, "DELETE FROM thread_items WHERE thread_id='task' AND item_id='i9000'")
        try f.item(projection, 8_000, "agentMessage", ["text": "New reply"], age: -3)
        await model.refresh(now: start.addingTimeInterval(4))
        XCTAssertEqual(model.feed.groups.compactMap(\.first.text), ["Current reply", "Edited"])
        model.catchUp()
        XCTAssertEqual(model.feed.groups.compactMap(\.first.text), ["New reply", "New post", "Current reply", "Edited"])
    }

    func testOriginalIsReachableWithAnEmptyOrSparseCurrentRollout() async throws {
        for sparse in [false, true] {
            let f = try Fixture()
            let projection = UUID().uuidString.lowercased()
            try f.add("task", rollout: "task_\(projection).jsonl")
            try f.turn("task", status: "completed", age: 1_000)
            try f.item("task", 2, "agentMessage", ["text": "Old update"], age: 900)
            try f.turn(projection, age: 400)
            if sparse { try f.item(projection, 50_000, "commandExecution", [:], age: 390) }
            let model = WatchModel(reader: CodexReader(location: f.location))
            await model.refresh(preferred: selected, now: start)
            let initial = try XCTUnwrap(model.task?.agents.first)
            XCTAssertTrue(model.feed.groups.isEmpty)
            XCTAssertEqual(model.task?.hasEarlier, true)
            model.earlier()
            await model.refresh(now: start.addingTimeInterval(1))
            XCTAssertEqual(model.feed.groups.compactMap(\.first.text), ["Old update"])
            XCTAssertEqual(model.task?.hasEarlier, false)
            XCTAssertEqual(model.task?.agents.first?.state, .quiet)
            XCTAssertEqual(model.task?.agents.first?.lastActive, initial.lastActive)
            XCTAssertEqual(model.task?.agents.first?.focus, initial.focus)
            XCTAssertEqual(model.task?.summary, "Last public update: Old update")
            XCTAssertEqual(model.task?.agents.first?.summary, "Last public update: Old update")
        }
    }

    func testLongRotatedConversationKeepsInitialReadsSmallAndReachesTheOriginalInNineLoads() async throws {
        let f = try Fixture()
        let projection = UUID().uuidString.lowercased()
        try f.add("task", rollout: "task_\(projection).jsonl")
        try f.turn(projection)
        try f.item("task", 2, "agentMessage", ["text": "Before rotation"])
        for ordinal in [900, 100_000, 399_999, 401_000, 405_500, 407_000] {
            try f.item(projection, ordinal, "agentMessage", ["text": String(ordinal)])
        }
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: selected, now: start)
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["407000", "405500"])
        model.earlier()
        await model.refresh(now: start)
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["407000", "405500", "401000"])
        for _ in 2...9 where model.task?.hasEarlier == true {
            model.earlier()
            await model.refresh(now: start)
        }
        XCTAssertEqual(model.task?.hasEarlier, false)
        XCTAssertEqual(model.task?.activities.count, 7)
        XCTAssertEqual(model.task?.activities.last?.text, "Before rotation")
    }

    func testRemovingTheTailOfAnOriginalRolloutRefillsItsLoadedRange() async throws {
        let f = try Fixture()
        let projection = UUID().uuidString.lowercased()
        try f.add("task", rollout: "task_\(projection).jsonl")
        try f.turn(projection)
        try f.item("task", 4_000, "agentMessage", ["text": "Older"])
        try f.item("task", 10_000, "agentMessage", ["text": "Withdrawn"])
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: selected, now: start)
        model.earlier()
        await model.refresh(now: start)
        XCTAssertEqual(model.task?.activities.compactMap(\.text), ["Withdrawn"])
        model.selectAll()
        try f.exec(.history, "DELETE FROM thread_items WHERE thread_id='task' AND rollout_ordinal=10000")
        await model.refresh(now: start.addingTimeInterval(1))
        XCTAssertEqual(model.tasks.first?.activities.compactMap(\.text), ["Older"])
        XCTAssertEqual(model.tasks.first?.hasEarlier, false)
        XCTAssertTrue(model.unseen.isEmpty)
    }

    func testRotationSkipsOnlyMatchingCopiesAndDoesNotBadgeOriginalHistory() async throws {
        let f = try Fixture()
        let projection = UUID().uuidString.lowercased()
        try f.add("task", rollout: "task_\(projection).jsonl")
        try f.exec(.history, "ALTER TABLE thread_items ADD COLUMN turn_id TEXT DEFAULT 't1'")
        for id in ["task", projection] {
            try f.turn(id)
            try f.item(id, 2, "agentMessage", ["text": "Copied reply"], age: 20)
            try f.item(id, 3, "agentMessage", ["text": id == "task" ? "Old" : "New"], age: 10)
        }
        try f.item("task", 4, "agentMessage", ["text": "Copied reply"], age: 20)
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: selected, now: start)
        model.earlier()
        model.selectAll()
        try f.item(projection, 5, "agentMessage", ["text": "Just arrived"], age: -1)
        await model.refresh(now: start.addingTimeInterval(2))
        let texts = try XCTUnwrap(model.tasks.first?.activities.compactMap(\.text))
        XCTAssertEqual(texts.sorted(), ["Copied reply", "Copied reply", "Just arrived", "New", "Old"])
        XCTAssertEqual(model.unseen, ["task": 1])
    }

    func testTitleMaskingKeepsLoadedMessagesAndInspectorEvenWhenIndexIsBusy() async throws {
        let f = try Fixture()
        try f.add("task", title: "Review password=fictional")
        try f.item("task", 600, "agentMessage", ["text": "Original"], age: 3_600)
        try f.item("task", 2_000, "agentMessage", ["text": "Middle"], age: 600)
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: selected, now: start)
        let reading = try XCTUnwrap(model.feed.groups.first { $0.first.text == "Original" })
        model.inspector = reading
        try f.item("task", 5_000, "agentMessage", ["text": "Latest"], age: -1)
        await model.refresh(now: start.addingTimeInterval(2))
        XCTAssertEqual(model.task?.activities.count, 3)
        model.redactTaskTitles = false
        await model.refresh(now: start.addingTimeInterval(3), force: true)
        XCTAssertEqual(model.task?.title, "Review password=fictional")
        XCTAssertEqual(model.inspector, reading)
        XCTAssertEqual(model.task?.activities.count, 3)

        let marker = try f.markChanging(.state)
        model.redactTaskTitles = true
        XCTAssertEqual(model.task?.title, "Review [redacted]")
        await model.refresh(now: start.addingTimeInterval(4), force: true)
        XCTAssertNotNil(model.snapshot.indexError)
        XCTAssertEqual(model.task?.title, "Review [redacted]")
        XCTAssertEqual(model.inspector, reading)
        try FileManager.default.removeItem(at: marker)
        await model.refresh(now: start.addingTimeInterval(5))
        XCTAssertNil(model.snapshot.indexError)
        XCTAssertEqual(model.task?.title, "Review [redacted]")
        XCTAssertEqual(model.task?.activities.count, 3)
        XCTAssertEqual(model.inspector, reading)
        XCTAssertTrue(model.feed.hasNew)
    }

    func testPagingThroughExpiredFallbackDoesNotBadgeAnOlderPageOrReleaseLiveArrivals() async throws {
        let f = try Fixture()
        try f.add("task")
        try f.item("task", 10, "agentMessage", ["text": "Older"], age: 86_400)
        try f.item("task", 6_000, "agentMessage", ["text": "Current"])
        try f.post("anchor", task: "task", author: "/root", sender: "task", text: "Reading")
        let background = WatchModel(reader: CodexReader(location: f.location))
        let detail = WatchModel(reader: CodexReader(location: f.location))
        for model in [background, detail] { await model.refresh(preferred: selected, now: start) }
        let reading = try XCTUnwrap(detail.feed.groups.first)
        detail.inspector = reading
        let marker = try f.markChanging(.history)
        background.earlier()
        background.selectAll()
        detail.earlier()
        for model in [background, detail] {
            await model.refresh(now: start.addingTimeInterval(1))
            await model.refresh(now: start.addingTimeInterval(32))
            XCTAssertEqual(model.tasks.first?.activities.compactMap(\.text), ["Reading"])
        }
        try FileManager.default.removeItem(at: marker)
        try f.item("task", 6_001, "agentMessage", ["text": "New"], age: -32)
        try f.post("later", task: "task", author: "/root", sender: "task", text: "New post", age: -32)
        for model in [background, detail] { await model.refresh(now: start.addingTimeInterval(33)) }
        XCTAssertEqual(background.tasks.first?.activities.count, 5)
        XCTAssertEqual(background.unseen, ["task": 2])
        XCTAssertEqual(detail.inspector, reading)
        XCTAssertEqual(detail.feed.groups.compactMap(\.first.text), ["Reading", "Current", "Older"])
        XCTAssertTrue(detail.feed.hasNew)
    }

    func testReturningChildKeepsItsExistingUnreadButNotHistoryRevealedByRestore() async throws {
        let f = try Fixture()
        try f.add("task")
        try f.add("qa", parent: "task", path: "/root/qa")
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: WatchSelection(project: "store"), now: start)
        try f.item("qa", 1, "agentMessage", ["text": "Still unread"], age: -1)
        await model.refresh(now: start.addingTimeInterval(2))
        XCTAssertEqual(model.unseen, ["task": 1])
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='qa'")
        try f.item("qa", 2, "agentMessage", ["text": "Backlog"], age: 86_400)
        await model.refresh(now: start.addingTimeInterval(4))
        XCTAssertTrue(model.unseen.isEmpty)
        try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='qa'")
        try f.item("qa", 3, "agentMessage", ["text": "Arrived now"], age: -5)
        await model.refresh(now: start.addingTimeInterval(6))
        XCTAssertEqual(model.tasks.first?.activities.count, 3)
        XCTAssertEqual(model.unseen, ["task": 2])
    }

    func testChildArchivedAndRestoredWhileHistoryIsBusyUsesItsOwnArrivalBoundary() async throws {
        let f = try Fixture()
        try f.add("task")
        try f.add("qa", parent: "task", path: "/root/qa")
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: WatchSelection(project: "store"), now: start)
        let marker = try f.markChanging(.history)
        try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='qa'")
        await model.refresh(now: start.addingTimeInterval(2))
        XCTAssertEqual(model.tasks.first?.agents.count, 1)
        try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='qa'")
        try f.item("qa", 2, "agentMessage", ["text": "Older backlog"], age: 800)
        try f.item("qa", 3, "agentMessage", ["text": "Concurrent"], age: -3)
        try f.item("task", 4, "agentMessage", ["text": "Delayed lead update"], age: 800)
        await model.refresh(now: start.addingTimeInterval(4))
        XCTAssertEqual(model.tasks.first?.agents.count, 2)
        try FileManager.default.removeItem(at: marker)
        await model.refresh(now: start.addingTimeInterval(6))
        XCTAssertEqual(model.tasks.first?.activities.count, 3)
        XCTAssertEqual(model.unseen, ["task": 2])
    }

    func testRestoredChildDoesNotBadgeBacklogOrClearUnrelatedUnreadMessages() async throws {
        for outage in [false, true] {
            let f = try Fixture()
            try f.add("task")
            try f.add("qa", parent: "task", path: "/root/qa")
            try f.item("qa", 2, "agentMessage", ["text": "Backlog"], age: 86_400)
            try f.exec(.state, "UPDATE threads SET archived=1 WHERE id='qa'")
            let model = WatchModel(reader: CodexReader(location: f.location))
            await model.refresh(preferred: WatchSelection(project: "store"), now: start)
            try f.item("task", 2, "agentMessage", ["text": "Lead update"], age: -1)
            try f.post("post", task: "task", author: "/root/qa", sender: "qa", text: "Existing post", age: -1)
            await model.refresh(now: start.addingTimeInterval(2))
            XCTAssertEqual(model.unseen, ["task": 2])
            try f.exec(.state, "UPDATE threads SET archived=0 WHERE id='qa'")
            try f.item("qa", 3, "agentMessage", ["text": "Concurrent"], age: -2)
            let marker = outage ? try f.markChanging(.history) : nil
            await model.refresh(now: start.addingTimeInterval(4))
            if let marker {
                XCTAssertFalse(model.snapshot.historyIsCurrent)
                try FileManager.default.removeItem(at: marker)
                await model.refresh(now: start.addingTimeInterval(5))
            }
            XCTAssertEqual(model.tasks.first?.activities.count, 4)
            XCTAssertEqual(model.unseen, ["task": 3])
            try f.item("qa", 4, "agentMessage", ["text": "Delayed"], age: 90)
            await model.refresh(now: start.addingTimeInterval(6))
            XCTAssertEqual(model.unseen, ["task": 4], "After discovery, delivery is by identity, not clock")
        }
    }
}
