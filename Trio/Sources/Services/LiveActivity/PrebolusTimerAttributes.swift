import ActivityKit
import SwiftUI

/// The pre-bolus timer's Live Activity, separate from the glucose one. Compiled into the app and the widget
/// extension. iOS draws the countdown from the dates, so it runs while Trio is suspended.
struct PrebolusTimerAttributes: ActivityAttributes {
    /// iOS redraws the activity when it goes stale. The stale date is first the moment the countdown reads 9:59, so
    /// the Lock Screen narrows it while Trio is suspended, then, once Trio has updated it, the end of the timer.
    struct ContentState: Codable, Hashable {
        let startDate: Date
        let endDate: Date
        /// Whether the countdown read 10:00 or more when Trio last updated it.
        let hasTwoMinuteDigits: Bool

        /// Remaining time at which the countdown first reads 9:59.
        private static let singleDigitRemaining: TimeInterval = 599

        init(startDate: Date, endDate: Date, at now: Date = Date()) {
            self.startDate = startDate
            self.endDate = endDate
            let remaining = min(endDate.timeIntervalSince(now), endDate.timeIntervalSince(startDate))
            hasTwoMinuteDigits = remaining > Self.singleDigitRemaining
        }

        var staleDate: Date {
            hasTwoMinuteDigits ? endDate.addingTimeInterval(-Self.singleDigitRemaining) : endDate
        }

        func showsTwoMinuteDigits(isStale: Bool) -> Bool {
            hasTwoMinuteDigits && !isStale
        }

        /// Stale before reaching single digits only means the countdown has narrowed.
        func isFinished(isStale: Bool) -> Bool {
            isStale && !hasTwoMinuteDigits
        }
    }

    let durationMinutes: Int
}

enum PrebolusTimerStyle {
    /// The middle stop of the bolus progress bar's gradient.
    static let tint = Color(red: 0.4862745098, green: 0.5450980392, blue: 0.9529411765)
}

/// Opens Trio on the Home tab.
enum PrebolusTimerLink {
    static let host = "prebolus-timer"
    static let url = URL(string: "Trio://\(host)")!
}
