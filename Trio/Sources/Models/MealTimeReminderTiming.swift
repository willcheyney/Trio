import Foundation

/// How "Remind Me to Eat" gets its length.
enum MealTimeReminderTiming: String, JSON, CaseIterable, Identifiable, Codable, Hashable {
    var id: String { rawValue }
    case fixed
    case glucose

    var displayName: String {
        switch self {
        case .fixed:
            return String(localized: "Fixed Times", comment: "Meal-time reminder timing option")
        case .glucose:
            return String(localized: "Based on Glucose", comment: "Meal-time reminder timing option")
        }
    }
}
