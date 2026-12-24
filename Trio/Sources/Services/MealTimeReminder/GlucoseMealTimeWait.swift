import Foundation

/// The wait between a meal bolus and eating worked out from glucose: mmol/L × 1.8 minutes, which is mg/dL ÷ 10,
/// using where glucose is heading rather than only where it is.
enum GlucoseMealTimeWait: Equatable {
    case minutes(Int)
    /// Glucose is low, or heading there: waiting with insulin on board would take it lower.
    case eatNow

    struct Reading {
        let date: Date
        let mgdL: Decimal
        let isManual: Bool
    }

    /// 4.0 mmol/L.
    static let lowLimit: Decimal = 72
    static let longestWait = 30

    private static let trendHorizon: TimeInterval = 15 * 60
    private static let trendWindow: TimeInterval = 20 * 60
    private static let shortestTrendSpan: TimeInterval = 4 * 60
    /// The age at which the algorithm also stops using a reading.
    private static let oldestUsableReading: TimeInterval = 12 * 60

    /// Nil without a recent reading. `readings` are newest first.
    init?(readings: [Reading], now: Date) {
        guard let latest = readings.first,
              now.timeIntervalSince(latest.date) <= Self.oldestUsableReading
        else { return nil }

        let projected = latest.mgdL + Self.expectedChange(readings: readings, now: now)
        guard min(latest.mgdL, projected) >= Self.lowLimit else {
            self = .eatNow
            return
        }
        let minutes = Int((projected as NSDecimalNumber).doubleValue / 10 + 0.5)
        self = .minutes(min(minutes, Self.longestWait))
    }

    /// The change over the next 15 minutes if the recent CGM trend continues. Fingersticks are left out, as
    /// their offset from the CGM would read as a trend.
    private static func expectedChange(readings: [Reading], now: Date) -> Decimal {
        let recent = readings.filter { !$0.isManual && now.timeIntervalSince($0.date) <= trendWindow }
        guard let newest = recent.first, let oldest = recent.last else { return 0 }
        let span = newest.date.timeIntervalSince(oldest.date)
        guard span >= shortestTrendSpan else { return 0 }
        return (newest.mgdL - oldest.mgdL) * Decimal(trendHorizon / span)
    }
}
