import Foundation
import Testing

@testable import Trio

@Suite("Glucose Meal-Time Wait Tests") struct GlucoseMealTimeWaitTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// CGM readings five minutes apart, newest first.
    private func cgm(_ values: Decimal..., newestAge: TimeInterval = 60) -> [GlucoseMealTimeWait.Reading] {
        values.enumerated().map { index, value in
            .init(date: now.addingTimeInterval(-newestAge - Double(index) * 300), mgdL: value, isManual: false)
        }
    }

    private func wait(_ readings: [GlucoseMealTimeWait.Reading]) -> GlucoseMealTimeWait? {
        GlucoseMealTimeWait(readings: readings, now: now)
    }

    @Test("Steady glucose waits mmol/L × 1.8 minutes") func testSteady() {
        #expect(wait(cgm(101, 101, 101, 101)) == .minutes(10)) // 5.6 mmol/L
        #expect(wait(cgm(180, 180, 180, 180)) == .minutes(18)) // 10 mmol/L
    }

    @Test("Falling glucose shortens the wait") func testFalling() {
        #expect(wait(cgm(150, 160, 170, 180)) == .minutes(12))
    }

    @Test("Rising glucose lengthens the wait") func testRising() {
        #expect(wait(cgm(150, 140, 130, 120)) == .minutes(18))
    }

    @Test("The trend is scaled to 15 minutes whatever the readings span") func testTrendSpan() {
        #expect(wait(cgm(150, 160)) == .minutes(12))
    }

    @Test("Low glucose means eat now, even when rising") func testLow() {
        #expect(wait(cgm(71, 71, 71, 71)) == .eatNow)
        #expect(wait(cgm(71, 61, 51, 41)) == .eatNow)
        #expect(wait(cgm(72, 72, 72, 72)) == .minutes(7))
    }

    @Test("Heading low within 15 minutes means eat now") func testHeadingLow() {
        #expect(wait(cgm(100, 110, 120, 130)) == .eatNow)
    }

    @Test("The wait is never longer than 30 minutes") func testLongestWait() {
        #expect(wait(cgm(380, 380, 380, 380)) == .minutes(30))
    }

    @Test("No recent reading gives no wait") func testNoRecentReading() {
        #expect(wait([]) == nil)
        #expect(wait(cgm(101, 101, newestAge: 13 * 60)) == nil)
    }

    @Test("A fingerstick sets the level but not the trend") func testFingerstick() {
        let fingerstick = GlucoseMealTimeWait.Reading(date: now, mgdL: 120, isManual: true)
        #expect(wait([fingerstick] + cgm(150, 150, 150, 150)) == .minutes(12))
    }
}
