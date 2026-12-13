import Foundation
import SwiftUI

// Compiled into the app, its widget extension, the watch app and its complication.

enum PrebolusTimerStyle {
    /// The middle stop of the bolus progress bar's gradient.
    static let tint = Color(red: 0.4862745098, green: 0.5450980392, blue: 0.9529411765)
}

/// Where the meal bolus came from, as written in the Nightscout log.
enum PrebolusTimerSource: String, Codable {
    case treatments
    case watch
    case quickPick
    /// The Test Timer button in Settings: no bolus, not logged.
    case test

    var logLabel: String {
        switch self {
        case .treatments: return "iPhone"
        case .watch: return "Apple Watch"
        case .quickPick: return "Quick Pick"
        case .test: return "Test"
        }
    }
}

/// A running pre-bolus timer, persisted across relaunches.
struct PrebolusTimerRun: Codable, Equatable {
    /// When the bolus finished delivering. The countdown holds at the full length until then.
    var startDate: Date
    let durationMinutes: Int
    let bolusUnits: Decimal
    let carbs: Decimal
    let source: PrebolusTimerSource
    /// False while the bolus is still delivering, when a failure or cancel withdraws the timer.
    var deliveryConfirmed: Bool = true
    /// Names this run, so a cancel the watch sent for it can't end a later one. Nil for a run saved before runs
    /// had one.
    var id: UUID? = UUID()

    var duration: TimeInterval { TimeInterval(durationMinutes * 60) }
    var endDate: Date { startDate.addingTimeInterval(duration) }

    func remaining(at now: Date) -> TimeInterval {
        min(max(endDate.timeIntervalSince(now), 0), duration)
    }

    /// 1 at the start, 0 at the end.
    func remainingFraction(at now: Date) -> Double {
        duration > 0 ? remaining(at: now) / duration : 0
    }
}

enum PrebolusTimerCancelReason: Equatable {
    case user
    case turnedOff
}

enum PrebolusTimerOutcome: Equatable {
    case finished
    case cancelled(at: Date, reason: PrebolusTimerCancelReason)
}

enum PrebolusTimerRules {
    static let defaultMinutes = 15
    static let minutesRange = 5 ... 45

    /// Carbs dated further back than this were logged after the meal, so start no timer.
    static let backdateTolerance: TimeInterval = 5 * 60
    /// Completion seen later than this after the pump's expected end means Trio was suspended, so the pump's
    /// time is used.
    static let completionTolerance: TimeInterval = 30
    /// Progress stopping this close to the expected end is a finished bolus, not an interrupted one.
    static let earlyStopTolerance: TimeInterval = 5

    /// A bolus with carbs in the same entry, not dated in the past.
    static func isMealBolus(bolusUnits: Decimal, carbs: Decimal, carbDate: Date, referenceDate: Date) -> Bool {
        bolusUnits > 0 && carbs > 0 && carbDate >= referenceDate.addingTimeInterval(-backdateTolerance)
    }

    static func deliveryEnd(expected: Date, observedCompleteAt observed: Date) -> Date {
        observed.timeIntervalSince(expected) > completionTolerance ? expected : observed
    }

    /// Omnipod reports "no bolus" as soon as the end time passes, often before its progress reaches 100 %.
    static func progressStoppedMeansDelivered(expectedEnd: Date, at now: Date) -> Bool {
        now >= expectedEnd.addingTimeInterval(-earlyStopTolerance)
    }

    static func clampedMinutes(_ minutes: Int) -> Int {
        min(max(minutes, minutesRange.lowerBound), minutesRange.upperBound)
    }

    /// "mm:ss", rounded up so it only reads 00:00 at the very end.
    static func clockString(_ seconds: TimeInterval) -> String {
        let whole = max(Int(seconds.rounded(.up)), 0)
        return String(format: "%02d:%02d", whole / 60, whole % 60)
    }

    /// The Nightscout note, dated at the timer's start so it sits beside the bolus.
    static func logNote(for run: PrebolusTimerRun, outcome: PrebolusTimerOutcome) -> String {
        let total = "\(run.durationMinutes) min"
        let status: String
        switch outcome {
        case .finished:
            status = "finished after \(total)"
        case let .cancelled(at, reason):
            // whole seconds, so elapsed and remaining add up to the length
            let elapsed = min(max(at.timeIntervalSince(run.startDate), 0), run.duration).rounded(.down)
            let reasonText = reason == .turnedOff ? " (timer turned off)" : ""
            status = "cancelled at \(clockString(elapsed)) of \(total)\(reasonText), "
                + "\(clockString(run.duration - elapsed)) remaining"
        }
        let units = NSDecimalNumber(decimal: run.bolusUnits).stringValue
        let grams = NSDecimalNumber(decimal: run.carbs).stringValue
        return "Pre-bolus timer \(status) | bolus \(units) U | carbs \(grams) g | via \(run.source.logLabel)"
    }
}

struct PrebolusTimerLogEntry: Codable, Equatable {
    let date: Date
    let note: String
}
