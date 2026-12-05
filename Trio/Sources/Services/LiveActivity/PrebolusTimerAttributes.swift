import ActivityKit
import SwiftUI

/// The pre-bolus timer's Live Activity, separate from the glucose one. Compiled into the app and the widget
/// extension. iOS draws the countdown from the dates, so it runs while Trio is suspended.
struct PrebolusTimerAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let startDate: Date
        let endDate: Date
        /// Minute digits on the countdown when Trio last updated it, so the Lock Screen can size the countdown to fit.
        let minuteDigits: Int

        init(startDate: Date, endDate: Date, at now: Date = Date()) {
            self.startDate = startDate
            self.endDate = endDate
            let remaining = min(endDate.timeIntervalSince(now), endDate.timeIntervalSince(startDate))
            minuteDigits = remaining >= 10 * 60 ? 2 : 1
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
