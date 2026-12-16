// SPDX-License-Identifier: MIT

import Cocoa
import ApplicationServices

/// What an app says about its focused window
enum FocusAnswer: Equatable {
    case window(CGWindowID)
    /// The app answered: none of its windows has focus, e.g. Finder with the desktop
    case noWindow
    /// Busy, just launched, or without Accessibility support
    case noAnswer
}

/// Remembers which window had focus when, like Alt-Tab on Windows. The on-screen stacking order is
/// not good enough: activating an app raises all of its windows, so they would come first as a group.
///
/// State belongs to the main thread; everything that waits for another app runs in the background.
public class WindowOrderTracker {
    public static let shared = WindowOrderTracker()

    private var order = FocusOrder()
    private var observers: [pid_t: AXObserver] = [:]
    /// Apps an observer is being set up for in the background
    private var registering = Set<pid_t>()
    /// When registering for an app last failed, so that not every press tries it again
    private var failedAt: [pid_t: CFTimeInterval] = [:]
    private let retryAfterFailure: CFTimeInterval = 30
    /// The event of the newest read per app; an older one stops trying
    private var currentRead: [pid_t: UInt64] = [:]
    /// The window just chosen in the switcher, until the app confirms it. It is shown first, so a
    /// quick second press goes back, but only a confirmed switch is remembered.
    private var choice: (window: CGWindowID, pid: pid_t, time: CFTimeInterval)?

    private static let timeout: Float = 0.25
    /// Waits before asking an app again that did not answer
    private static let retryDelays: [TimeInterval] = [0.3, 0.6, 1.2, 2.4]
    private static let queue = DispatchQueue(label: "AltSwitch.focus", qos: .userInitiated, attributes: .concurrent)

    private init() {}

    public func start() {
        // Until focus changes are seen, the stacking order is the best guess
        seedFromStackingOrder()
        observeRunningApps()
        if let front = frontPID {
            readFocusedWindow(of: front, reason: "launch")
        }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if let choice = self.choice, choice.pid != app.processIdentifier {
                self.choice = nil
            }
            // Switching apps does not change the app's own focused window, so no AX notification comes
            self.readFocusedWindow(of: app.processIdentifier, reason: "activated")
            // An app slow to launch was not ready when it was first tried
            self.observe(app)
        }
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            // A freshly launched app answers Accessibility calls only after a moment
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self?.observe(app)
            }
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            self.stopObserving(pid)
            self.failedAt[pid] = nil
            self.currentRead[pid] = nil
            self.order.forget(pid: pid)
        }
    }

    private var frontPID: pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    // MARK: - Window list

    /// Windows the user worked in (they had keyboard focus), so they are real windows even if they
    /// look like helpers, e.g. a small popup
    var focusedWindows: Set<CGWindowID> { order.focusedWindows }

    /// Number for a press happening now, see `sorted`
    func notePress() -> UInt64 { order.nextEvent() }

    /// Orders a window list by last focus. `front` is the app in front at the press (`event`) and
    /// `answer` what it said about its focused window while the list was read.
    func sorted(_ windows: [WindowItem], front: pid_t?, answer: FocusAnswer, event: UInt64) -> [WindowItem] {
        var current: CGWindowID?
        if let choice = activeChoice {
            current = choice.window
        }
        if let front = front {
            switch answer {
            case .window(let id):
                // The app may still name the window it had before the one just chosen
                let isLeaving = activeChoice.map { $0.pid == front && $0.window != id } ?? false
                if !isLeaving, order.offer(id, pid: front, event: event) {
                    commit(pid: front, event: event, reason: "press")
                }
            case .noWindow:
                break
            case .noAnswer:
                // Shown first but not remembered: the stacking order is only a guess, the
                // read started when the app was activated keeps asking
                current = current ?? windows.first { $0.pid == front && $0.isOnScreen }?.id
            }
        }
        let sorted = order.sorted(windows, current: current)
        FocusLog.log("list: " + sorted.map {
            "\($0.appName) \($0.id)" + ($0.id == current ? " (assumed)" : order.focusedWindows.contains($0.id) ? "" : " (never focused)")
        }.joined(separator: ", "))
        return sorted
    }

    /// Picks up apps that were not ready before, or Accessibility permission granted after launch
    func observeRunningApps(_ regularApps: [NSRunningApplication]? = nil) {
        for app in regularApps ?? NSWorkspace.shared.runningApplications {
            observe(app)
        }
    }

    // MARK: - Switching

    private var activeChoice: (window: CGWindowID, pid: pid_t, time: CFTimeInterval)? {
        guard let choice = choice, CACurrentMediaTime() - choice.time < 1 else { return nil }
        return choice
    }

    /// The user chose the window in the switcher
    func choose(_ item: WindowItem) {
        FocusLog.log("chosen: \(item.appName) \(item.id)")
        choice = (item.id, item.pid, CACurrentMediaTime())
    }

    /// The window was raised. Between two windows of one app no activation follows, so ask here.
    func choiceRaised(_ item: WindowItem) {
        guard frontPID == item.pid else { return }
        readFocusedWindow(of: item.pid, reason: "after switch")
    }

    // MARK: - Focus events

    private func readFocusedWindow(of pid: pid_t, reason: String) {
        guard pid != NSRunningApplication.current.processIdentifier else { return }
        let event = order.nextEvent()
        currentRead[pid] = event
        read(pid: pid, event: event, attempt: 0, reason: reason)
    }

    private func read(pid: pid_t, event: UInt64, attempt: Int, reason: String) {
        Self.queue.async { [weak self] in
            let answer = Self.askFocusedWindow(of: pid)
            DispatchQueue.main.async {
                self?.handle(answer, pid: pid, event: event, attempt: attempt, reason: reason)
            }
        }
    }

    private func handle(_ answer: FocusAnswer, pid: pid_t, event: UInt64, attempt: Int, reason: String) {
        // A newer read is on its way, or the app has reported a change since
        guard currentRead[pid] == event, !order.hasAnswer(pid: pid, since: event) else { return }
        let canRetry = attempt < Self.retryDelays.count

        switch answer {
        case .window(let id):
            // Switching Spaces takes a moment: until then the app names the window it had before
            if canRetry, let choice = activeChoice, choice.pid == pid, choice.window != id {
                retry(pid: pid, event: event, attempt: attempt, reason: reason)
            } else {
                offer(id, pid: pid, event: event, reason: reason)
            }
        case .noWindow:
            FocusLog.log("\(Self.name(of: pid)) has no focused window (\(reason))")
        case .noAnswer:
            FocusLog.log("no answer from \(Self.name(of: pid)), attempt \(attempt + 1) (\(reason))")
            if canRetry {
                retry(pid: pid, event: event, attempt: attempt, reason: reason)
            } else if frontPID == pid {
                assumeTopmostWindow(of: pid, event: event)
            }
        }
    }

    private func retry(pid: pid_t, event: UInt64, attempt: Int, reason: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelays[attempt]) { [weak self] in
            guard let self = self, self.currentRead[pid] == event else { return }
            self.read(pid: pid, event: event, attempt: attempt + 1, reason: reason)
        }
    }

    /// Last resort for an app that never answers: its window would stay at the end of the list
    /// although the user works in it
    private func assumeTopmostWindow(of pid: pid_t, event: UInt64) {
        Self.queue.async { [weak self] in
            let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            guard let id = Self.topmostWindow(of: pid, in: infoList) else { return }
            DispatchQueue.main.async {
                self?.offer(id, pid: pid, event: event, reason: "stacking order")
            }
        }
    }

    /// An app reported that its focused window changed. Apps do so in the background too (a window
    /// opens or closes there), but the user is not in that window: only the app in front counts.
    /// An app just coming to the front is read when it is activated.
    private func focusedWindowChanged(to window: AXUIElement) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success else { return }
        guard pid == frontPID else {
            FocusLog.log("ignored: \(Self.name(of: pid)) changed its window in the background")
            return
        }
        let event = order.nextEvent()
        Self.queue.async { [weak self] in
            guard let id = Self.windowID(of: window) else { return }
            DispatchQueue.main.async {
                self?.offer(id, pid: pid, event: event, reason: "changed")
            }
        }
    }

    /// Remembers the window once the app has been quiet for a moment
    private func offer(_ id: CGWindowID, pid: pid_t, event: UInt64, reason: String) {
        guard order.offer(id, pid: pid, event: event) else { return }
        let isLeaving = activeChoice.map { $0.pid == pid && $0.window != id } ?? false
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleTime(isLeaving: isLeaving)) { [weak self] in
            self?.commit(pid: pid, event: event, reason: reason)
        }
    }

    private func commit(pid: pid_t, event: UInt64, reason: String) {
        guard let id = order.settle(pid: pid, event: event) else { return }
        if choice?.window == id {
            choice = nil
        }
        FocusLog.log("focus: \(Self.name(of: pid)) \(id) (\(reason))")
    }

    /// How long an app must be quiet. Raising all its windows, an app names one every ~30 ms; on
    /// its own, without the user doing anything, it may take longer (times as measured by AltTab).
    private static func settleTime(isLeaving: Bool) -> TimeInterval {
        let inputs: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .leftMouseUp, .scrollWheel]
        let sinceInput = inputs.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        return isLeaving || sinceInput > 0.5 ? 0.4 : 0.06
    }

    // MARK: - Asking apps (background only)

    static func askFocusedWindow(of pid: pid_t) -> FocusAnswer {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, timeout)
        var value: AnyObject?
        switch AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) {
        case .success:
            guard let window = value, CFGetTypeID(window) == AXUIElementGetTypeID(),
                  let id = windowID(of: window as! AXUIElement) else { return .noWindow }
            return .window(id)
        case .noValue:
            return .noWindow
        default:
            return .noAnswer
        }
    }

    /// For a sheet (e.g. a password prompt) its window: that is the one in the switcher
    private static func windowID(of element: AXUIElement) -> CGWindowID? {
        let window = parentWindow(ofSheet: element) ?? element
        var id: CGWindowID = 0
        guard let getWindow = dynamicAXUIElementGetWindow,
              getWindow(window, &id) == .success, id != 0 else {
            return nil
        }
        return id
    }

    private static func parentWindow(ofSheet element: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var role: AnyObject?
        var parent: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXSheetRole as String,
              AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &parent) == .success,
              let parent = parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
            return nil
        }
        return (parent as! AXUIElement)
    }

    /// The app's frontmost window of a usable size; `infoList` is in front-to-back order
    static func topmostWindow(of pid: pid_t, in infoList: [[String: Any]]) -> CGWindowID? {
        for info in infoList {
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  info[kCGWindowAlpha as String] as? Double ?? 1 >= 0.05,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= WindowFilter.minimumSize, bounds.height >= WindowFilter.minimumSize else {
                continue
            }
            return info[kCGWindowNumber as String] as? CGWindowID
        }
        return nil
    }

    private static func name(of pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
    }

    private func seedFromStackingOrder() {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return
        }
        order.seed(infoList.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { return nil }
            return info[kCGWindowNumber as String] as? CGWindowID
        })
    }

    // MARK: - Observers

    private func observe(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard observers[pid] == nil, !registering.contains(pid),
              app.activationPolicy == .regular,
              pid != NSRunningApplication.current.processIdentifier,
              PermissionsManager.shared.isAccessibilityGranted else {
            return
        }
        if let failed = failedAt[pid], CACurrentMediaTime() - failed < retryAfterFailure {
            return
        }

        registering.insert(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        Self.queue.async { [weak self] in
            let observer = Self.makeObserver(pid: pid, refcon: refcon)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.registering.remove(pid)
                guard !app.isTerminated else { return }
                guard let observer = observer else {
                    self.failedAt[pid] = CACurrentMediaTime()
                    return
                }
                self.failedAt[pid] = nil
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                self.observers[pid] = observer
            }
        }
    }

    /// Registering waits for the app
    private static func makeObserver(pid: pid_t, refcon: UnsafeMutableRawPointer) -> AXObserver? {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon = refcon else { return }
            let tracker = Unmanaged<WindowOrderTracker>.fromOpaque(refcon).takeUnretainedValue()
            tracker.focusedWindowChanged(to: element)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer = observer else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, timeout)
        guard AXObserverAddNotification(observer, appElement, kAXFocusedWindowChangedNotification as CFString, refcon) == .success else {
            return nil
        }
        return observer
    }

    private func stopObserving(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}
