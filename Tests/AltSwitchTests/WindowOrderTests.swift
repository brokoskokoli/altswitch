// SPDX-License-Identifier: MIT

import CoreGraphics
import Testing
@testable import AltSwitch

struct WindowOrderTests {
    private func item(_ id: CGWindowID) -> WindowItem {
        WindowItem(id: id, pid: 1, appName: "App", windowTitle: "\(id)", bounds: .zero, appIcon: nil, thumbnail: nil)
    }

    private func info(_ id: CGWindowID, pid: pid_t, layer: Int = 0, width: Int = 800, alpha: Double = 1) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": width, "Height": 600]
        ]
    }

    /// The app names `window` for `event` and then stays quiet
    private func focus(_ order: inout FocusOrder, _ window: CGWindowID, pid: pid_t, event: UInt64? = nil) {
        let event = event ?? order.nextEvent()
        _ = order.offer(window, pid: pid, event: event)
        _ = order.settle(pid: pid, event: event)
    }

    @Test func lastFocusedComesFirstAndUnknownWindowsStayBehind() {
        var order = FocusOrder()
        order.seed([2, 1])
        focus(&order, 3, pid: 1)
        focus(&order, 4, pid: 1)
        focus(&order, 3, pid: 1)
        let windows = [item(5), item(1), item(2), item(3), item(4)]
        #expect(order.sorted(windows).map(\.id) == [3, 4, 2, 1, 5])
        #expect(order.sorted(windows, current: 5).map(\.id) == [5, 3, 4, 2, 1])
    }

    @Test func raisingAllWindowsCountsOnlyTheLastOne() {
        var order = FocusOrder()
        focus(&order, 1, pid: 1)
        focus(&order, 9, pid: 2)
        let events = [CGWindowID(2), 3, 1].map { window -> UInt64 in
            let event = order.nextEvent()
            _ = order.offer(window, pid: 1, event: event)
            return event
        }
        let settled = events.map { order.settle(pid: 1, event: $0) }
        #expect(settled == [nil, nil, 1])
        #expect(order.sorted([item(1), item(2), item(3), item(9)]).map(\.id) == [1, 9, 2, 3])
    }

    @Test func lateAnswerCountsForTheTimeOfItsEvent() {
        var order = FocusOrder()
        focus(&order, 1, pid: 1)
        let excelActivated = order.nextEvent()
        focus(&order, 3, pid: 3)
        // Excel answers only now, the user is already in window 3
        focus(&order, 2, pid: 2, event: excelActivated)
        #expect(order.sorted([item(1), item(2), item(3)]).map(\.id) == [3, 2, 1])
    }

    @Test func olderAnswerOfTheSameAppIsDropped() {
        var order = FocusOrder()
        let activated = order.nextEvent()
        focus(&order, 2, pid: 1)
        let accepted = order.offer(1, pid: 1, event: activated)
        #expect(!accepted)
        #expect(order.hasAnswer(pid: 1, since: activated))
    }

    @Test func busyAppFallsBackToItsTopmostRealWindow() {
        let list = [
            info(1, pid: 7),
            info(2, pid: 8, layer: 25),
            info(3, pid: 8, width: 40),
            info(4, pid: 8, alpha: 0),
            info(5, pid: 8),
            info(6, pid: 8)
        ]
        #expect(WindowOrderTracker.topmostWindow(of: 8, in: list) == 5)
        #expect(WindowOrderTracker.topmostWindow(of: 9, in: list) == nil)
    }
}
