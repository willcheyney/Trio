import ActivityKit
import Foundation

/// The pre-bolus timer's Live Activity, separate from the glucose one. Compiled into the app and the widget
/// extension. iOS draws the countdown from the dates, so it runs while Trio is suspended.
struct PrebolusTimerAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let startDate: Date
        let endDate: Date
    }

    let durationMinutes: Int
}

/// Opens Trio on the Home tab.
enum PrebolusTimerLink {
    static let host = "prebolus-timer"
    static let url = URL(string: "Trio://\(host)")!
}
