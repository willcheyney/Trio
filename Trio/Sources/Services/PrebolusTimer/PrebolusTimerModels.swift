import Foundation

/// Where the meal bolus that started a pre-bolus timer came from. Written into the Nightscout log.
enum PrebolusTimerSource: String, Codable {
    case treatments
    case watch
    case quickPick

    var logLabel: String {
        switch self {
        case .treatments: return "iPhone"
        case .watch: return "Apple Watch"
        case .quickPick: return "Quick Pick"
        }
    }
}

/// A meal bolus that will start a pre-bolus timer once the pump finishes delivering it.
struct PrebolusMealBolus: Equatable {
    let bolusUnits: Decimal
    let carbs: Decimal
    let source: PrebolusTimerSource
}

/// A running pre-bolus timer. Persisted so it survives Trio being closed or relaunched.
struct PrebolusTimerRun: Codable, Equatable {
    let id: UUID
    /// When the meal bolus finished delivering. Set from the pump's expected end as soon as it accepts the
    /// bolus, and corrected if delivery is seen to end at another time. The countdown holds at the full length
    /// until then.
    var startDate: Date
    let durationMinutes: Int
    let bolusUnits: Decimal
    let carbs: Decimal
    let source: PrebolusTimerSource
    /// False while the bolus is still delivering: a cancel, failure or interruption then withdraws the timer.
    var deliveryConfirmed: Bool = true

    var duration: TimeInterval { TimeInterval(durationMinutes * 60) }
    var endDate: Date { startDate.addingTimeInterval(duration) }

    func remaining(at now: Date) -> TimeInterval {
        min(max(endDate.timeIntervalSince(now), 0), duration)
    }

    /// 1 at the start, 0 at the end: the bar shrinks as the timer runs down.
    func remainingFraction(at now: Date) -> Double {
        guard duration > 0 else { return 0 }
        return remaining(at: now) / duration
    }
}

enum PrebolusTimerCancelReason: Equatable {
    /// The X on the Home tab.
    case user
    /// The timer was switched off in Settings while it was running.
    case turnedOff
}

enum PrebolusTimerOutcome: Equatable {
    case finished
    case cancelled(at: Date, reason: PrebolusTimerCancelReason)
}

enum PrebolusTimerRules {
    static let defaultMinutes = 15
    static let minutesRange = 5 ... 45

    /// Carbs dated further back than this are a meal logged after the fact, not one about to be eaten.
    static let backdateTolerance: TimeInterval = 5 * 60

    /// Only a bolus with carbs in the same entry is a meal. A bolus on its own is a correction, and carbs,
    /// fat or protein on their own need no timer. Carbs logged retrospectively don't start one either.
    ///
    /// - Parameter referenceDate: the time the carb date is compared with. On the Treatments screen it is
    ///   when the screen opened, so time spent on the screen never counts as backdating.
    static func isMealBolus(bolusUnits: Decimal, carbs: Decimal, carbDate: Date, referenceDate: Date) -> Bool {
        guard bolusUnits > 0, carbs > 0 else { return false }
        return carbDate >= referenceDate.addingTimeInterval(-backdateTolerance)
    }

    /// How long after the pump's expected end Trio can notice completion and still use its own clock.
    static let completionTolerance: TimeInterval = 30

    /// When the bolus finished. Trio notices completion from its progress reports, which pause while iOS keeps
    /// Trio asleep (the phone locked after bolusing). Noticed later than the tolerance, the pump's own end time
    /// is the true one; noticed in time, or earlier than expected, the moment it was seen is.
    static func deliveryEnd(expected: Date, observedCompleteAt observed: Date) -> Date {
        observed.timeIntervalSince(expected) > completionTolerance ? expected : observed
    }

    /// How long before the pump's expected end its progress can stop and still be a finished bolus.
    static let earlyStopTolerance: TimeInterval = 5

    /// Whether a bolus whose progress reports stopped had finished. Omnipod reports "no bolus" as soon as the end
    /// time passes, and with the phone locked that often reaches Trio before the progress ticker's 100 %, so a stop
    /// at or after the end is a delivered bolus. A stop well before it is an interruption (an occlusion, say).
    static func progressStoppedMeansDelivered(expectedEnd: Date, at now: Date) -> Bool {
        now >= expectedEnd.addingTimeInterval(-earlyStopTolerance)
    }

    static func clampedMinutes(_ minutes: Int) -> Int {
        min(max(minutes, minutesRange.lowerBound), minutesRange.upperBound)
    }

    /// "mm:ss", rounding up so the card reads 15:00 at the start and only shows 00:00 at the very end.
    static func clockString(_ seconds: TimeInterval) -> String {
        let whole = max(Int(seconds.rounded(.up)), 0)
        return String(format: "%02d:%02d", whole / 60, whole % 60)
    }

    /// The Nightscout note for a timer that has ended. It is dated at the timer's start (the moment the bolus
    /// finished), so it sits beside the bolus and carbs in Nightscout.
    static func logNote(for run: PrebolusTimerRun, outcome: PrebolusTimerOutcome) -> String {
        let total = "\(run.durationMinutes) min"
        let status: String
        switch outcome {
        case .finished:
            status = "finished after \(total)"
        case let .cancelled(at, reason):
            // whole seconds, so elapsed and remaining always add up to the timer length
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

/// A log note waiting to reach Nightscout, kept until the upload succeeds.
struct PrebolusTimerLogEntry: Codable, Equatable {
    let date: Date
    let note: String
}
