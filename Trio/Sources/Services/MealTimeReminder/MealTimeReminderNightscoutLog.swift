import Foundation

/// Writes a Note to Nightscout when a meal-time reminder finishes or is cancelled, dated at the
/// reminder's start so it sits beside the bolus. Notes Nightscout doesn't accept are kept, across
/// launches, and sent with the next one.
@MainActor final class MealTimeReminderNightscoutLog {
    struct Entry: Codable, Equatable {
        let date: Date
        let note: String
    }

    /// The key the pre-bolus timer used, so notes it couldn't send before the update still go.
    private static let unsentKey = "prebolusTimer.unsentLog"
    private static let unsentLimit = 200

    private let upload: (_ note: String, _ date: Date) async -> Bool
    private let defaults: UserDefaults
    private var isFlushing = false

    init(defaults: UserDefaults = .standard, upload: @escaping (_ note: String, _ date: Date) async -> Bool) {
        self.defaults = defaults
        self.upload = upload
    }

    func reminderFinished(_ reminder: PendingMealTimeReminder) {
        guard let startDate = reminder.startDate else { return }
        record(Entry(date: startDate, note: Self.note(for: reminder, startDate: startDate, cancelledAt: nil)))
    }

    /// Nothing is written for one cancelled before its countdown started: the bolus never finished delivering.
    func reminderCancelled(_ reminder: PendingMealTimeReminder, at date: Date) {
        guard let startDate = reminder.startDate, date >= startDate else { return }
        record(Entry(date: startDate, note: Self.note(for: reminder, startDate: startDate, cancelledAt: date)))
    }

    /// Sends any notes left over from an earlier launch.
    func flush() {
        guard !isFlushing, !unsent.isEmpty else { return }
        isFlushing = true
        Task {
            defer { isFlushing = false }
            for entry in unsent {
                guard await upload(entry.note, entry.date) else { return }
                unsent.removeAll { $0 == entry }
            }
        }
    }

    private func record(_ entry: Entry) {
        debug(.bolus, "Meal-time reminder: \(entry.note)")
        unsent.append(entry)
        flush()
    }

    private var unsent: [Entry] {
        get {
            guard let data = defaults.data(forKey: Self.unsentKey) else { return [] }
            return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        }
        set {
            let kept = Array(newValue.suffix(Self.unsentLimit))
            if kept.isEmpty {
                defaults.removeObject(forKey: Self.unsentKey)
            } else if let data = try? JSONEncoder().encode(kept) {
                defaults.set(data, forKey: Self.unsentKey)
            }
        }
    }

    /// e.g. "Pre-bolus timer finished after 20 min | bolus 4 U | carbs 50 g", or
    /// "Pre-bolus timer cancelled at 05:00 of 20 min, 15:00 remaining | bolus 4 U | carbs 50 g".
    nonisolated static func note(for reminder: PendingMealTimeReminder, startDate: Date, cancelledAt: Date?) -> String {
        let length = max(reminder.fireDate.timeIntervalSince(startDate), 0).rounded()
        let total = "\(Int((length / 60).rounded())) min"
        let status: String
        if let cancelledAt {
            // whole seconds, so elapsed and remaining add up to the length
            let elapsed = min(max(cancelledAt.timeIntervalSince(startDate), 0), length).rounded(.down)
            status = "cancelled at \(clockString(elapsed)) of \(total), \(clockString(length - elapsed)) remaining"
        } else {
            status = "finished after \(total)"
        }
        let units = NSDecimalNumber(decimal: reminder.bolusAmount).stringValue
        let grams = NSDecimalNumber(decimal: reminder.carbs).stringValue
        return "Pre-bolus timer \(status) | bolus \(units) U | carbs \(grams) g"
    }

    /// "mm:ss" of whole seconds.
    nonisolated static func clockString(_ seconds: TimeInterval) -> String {
        let whole = max(Int(seconds), 0)
        return String(format: "%02d:%02d", whole / 60, whole % 60)
    }
}
