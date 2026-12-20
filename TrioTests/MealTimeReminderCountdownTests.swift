import Foundation
import Testing

@testable import Trio

@Suite("Meal-Time Reminder Countdown Tests") struct MealTimeReminderCountdownTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test("Holds at the full length while the bolus is still delivering") func testHoldsUntilDelivered() {
        let start = now.addingTimeInterval(90)
        let fireDate = start.addingTimeInterval(15 * 60)

        let range = MealTimeReminderCountdown.range(start: start, fireDate: fireDate, now: now)

        #expect(range == start ... fireDate)
    }

    @Test("Holds at the whole length when the alarm fires a moment late") func testHoldsAtWholeLength() {
        let start = now.addingTimeInterval(90)
        let fireDate = start.addingTimeInterval(15 * 60 + 0.004)

        let range = MealTimeReminderCountdown.range(start: start, fireDate: fireDate, now: now)

        #expect(range.upperBound.timeIntervalSince(range.lowerBound) == 15 * 60)
        #expect(range.upperBound == fireDate)
    }

    @Test("Counts down from now once delivery has ended") func testCountsDownAfterDelivery() {
        let start = now.addingTimeInterval(-60)
        let fireDate = start.addingTimeInterval(15 * 60)

        #expect(MealTimeReminderCountdown.range(start: start, fireDate: fireDate, now: now) == now ... fireDate)
    }

    @Test("A reminder saved without a start counts down from now") func testMissingStart() {
        let fireDate = now.addingTimeInterval(10 * 60)

        #expect(MealTimeReminderCountdown.range(start: nil, fireDate: fireDate, now: now) == now ... fireDate)
    }

    @Test("A render after the fire date stays a valid, empty range") func testAfterFireDate() {
        let fireDate = now.addingTimeInterval(-5)

        #expect(
            MealTimeReminderCountdown
                .range(start: fireDate.addingTimeInterval(-60), fireDate: fireDate, now: now) == now ... now
        )
    }
}
