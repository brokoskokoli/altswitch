// SPDX-License-Identifier: MIT

import CoreGraphics

/// When each window last had focus. Pure state, so the rules can be tested; WindowOrderTracker
/// feeds it. Apps answer late and in any order: every event gets a number when it happens, and an
/// answer counts for the time of its event, not for the time it arrives.
struct FocusOrder {
    private var counter: UInt64 = 0
    private var lastFocus: [CGWindowID: UInt64] = [:]
    /// Stacking order at launch, the best guess for windows never seen focused
    private var seedRank: [CGWindowID: Int] = [:]
    private var latestAnswer: [pid_t: UInt64] = [:]
    private var pending: [pid_t: (window: CGWindowID, event: UInt64)] = [:]

    var focusedWindows: Set<CGWindowID> { Set(lastFocus.keys) }

    mutating func seed(_ windows: [CGWindowID]) {
        seedRank = Dictionary(windows.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
    }

    /// Number for something that happens now
    mutating func nextEvent() -> UInt64 {
        counter += 1
        return counter
    }

    /// The app named its focused window. Replaces an answer of the app still waiting to settle: an
    /// app raising all its windows names each of them, and only the last one is where the user is.
    /// Returns false if the app has already answered for a later event.
    mutating func offer(_ window: CGWindowID, pid: pid_t, event: UInt64) -> Bool {
        guard event >= latestAnswer[pid] ?? 0 else { return false }
        latestAnswer[pid] = event
        pending[pid] = (window, event)
        return true
    }

    /// The app has been quiet since `event`: its answer counts. nil if a newer one replaced it.
    mutating func settle(pid: pid_t, event: UInt64) -> CGWindowID? {
        guard let answer = pending[pid], answer.event == event else { return nil }
        pending[pid] = nil
        lastFocus[answer.window] = max(event, lastFocus[answer.window] ?? 0)
        // Closed windows linger here; the newest are enough to order what is open
        if lastFocus.count > 400 {
            lastFocus = Dictionary(uniqueKeysWithValues: lastFocus.sorted { $0.value > $1.value }.prefix(200).map { ($0.key, $0.value) })
        }
        return answer.window
    }

    func hasAnswer(pid: pid_t, since event: UInt64) -> Bool {
        latestAnswer[pid] ?? 0 >= event
    }

    /// The app quit; another one may get its PID
    mutating func forget(pid: pid_t) {
        latestAnswer[pid] = nil
        pending[pid] = nil
    }

    /// Most recently focused first, windows never seen focused behind them. `current`: the window
    /// known to be in front although its focus is not confirmed yet.
    func sorted(_ windows: [WindowItem], current: CGWindowID? = nil) -> [WindowItem] {
        func key(_ id: CGWindowID) -> (UInt64, Int) {
            (id == current ? .max : lastFocus[id] ?? 0, seedRank[id] ?? .max)
        }
        return windows.enumerated().map { (key: key($0.element.id), offset: $0.offset, item: $0.element) }.sorted { a, b in
            if a.key.0 != b.key.0 { return a.key.0 > b.key.0 }
            if a.key.1 != b.key.1 { return a.key.1 < b.key.1 }
            return a.offset < b.offset
        }.map(\.item)
    }
}
