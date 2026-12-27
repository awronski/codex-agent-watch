import AppKit
import SwiftUI
import XCTest
@testable import AgentWatchCore
@testable import AgentWatchUI

@MainActor
final class ActivityRowTests: XCTestCase {
    /// Exercise SwiftUI hit testing, not just the action behind the button.
    /// Events go directly to this test's transparent window, never the desktop.
    func testActivityRowDecorationsOpenDetailsAndNamesNavigate() async throws {
        let f = try Fixture()
        try f.add("task", title: "Checkout")
        try f.add("qa", parent: "task", path: "/root/qa")
        try f.post("post", task: "task", author: "/root/qa", sender: "qa", targets: ["/root"],
                   text: "Ready to check.", age: Fixture.time - Int64(Date.now.timeIntervalSince1970))
        let model = WatchModel(reader: CodexReader(location: f.location))
        await model.refresh(preferred: WatchSelection(project: "store", scope: WatchScope(task: "task")))
        let task = try XCTUnwrap(model.task)
        let group = try XCTUnwrap(model.feed.groups.first)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 120),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView:
            ActivityRow(model: model, task: task, group: group, originals: false, selected: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        )
        window.contentView = view
        // SwiftUI starts routing pointer events only once the window is ordered.
        window.alphaValue = 0
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            let point = view.convert(NSPoint(x: x, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            await Task.yield()
        }
        let width = view.bounds.width
        for (area, x, y) in [("body", 92.0, 55.0), ("avatar", 27, 33), ("arrow", 92, 27), ("pin", 155, 27),
                             ("space", width / 2, 27), ("time", width - 54, 27), ("chevron", width - 16, 27)] {
            try await click(x, y)
            XCTAssertEqual(model.inspector?.id, group.id, area)
            XCTAssertNil(model.agent, area)
            model.inspector = nil
        }
        try await click(65, 27)
        XCTAssertEqual(model.agent?.id, "qa")
        XCTAssertNil(model.inspector)
        model.selectTask(task)
        try await click(122, 27)
        XCTAssertEqual(model.agent?.id, "task", "Clicking Lead should open the receiving agent")
        XCTAssertNil(model.inspector)
    }
}
