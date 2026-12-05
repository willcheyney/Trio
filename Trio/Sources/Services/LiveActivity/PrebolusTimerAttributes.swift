import ActivityKit
import Foundation

/// The pre-bolus timer's lock screen and Dynamic Island Live Activity.
///
/// It is separate from the glucose Live Activity so that one is never touched. The countdown is drawn by
/// iOS from `endDate`, so it keeps ticking while Trio is suspended. This file is compiled into both the
/// app and the widget extension.
struct PrebolusTimerAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let startDate: Date
        let endDate: Date
    }

    /// The timer length the user set, in whole minutes, for "of 15 min".
    let durationMinutes: Int
}

enum PrebolusTimerLink {
    /// Opens Trio on the Home tab, from the Live Activity, the Dynamic Island or the finished notification.
    static let url = URL(string: "Trio://prebolus-timer")!
    static let host = "prebolus-timer"
}
