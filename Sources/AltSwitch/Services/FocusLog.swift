// SPDX-License-Identifier: MIT

import Foundation
import os

/// Log of what changes the window order, off by default: for "the order is wrong" reports. App
/// names and window IDs only, no window titles. Turn it on with
/// `defaults write com.stefanrichter.altswitch FocusLog -bool YES` and relaunch, then read with
/// `log show --last 1h --predicate 'subsystem == "com.stefanrichter.altswitch" AND category == "focus"'`.
enum FocusLog {
    static let isEnabled = UserDefaults.standard.bool(forKey: "FocusLog")
    private static let logger = Logger(subsystem: "com.stefanrichter.altswitch", category: "focus")

    static func log(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let text = message()
        logger.notice("\(text, privacy: .public)")
    }
}
