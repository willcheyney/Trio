import Foundation
import Testing

@testable import Trio

@Suite("Pre-bolus timer rules") struct PrebolusTimerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func run(minutes: Int = 15) -> PrebolusTimerRun {
        PrebolusTimerRun(
            startDate: now,
            durationMinutes: minutes,
            bolusUnits: 4.5,
            carbs: 45,
            source: .treatments
        )
    }

    // MARK: - What counts as a meal bolus

    @Test("A bolus with carbs entered now is a meal bolus") func bolusWithCarbs() {
        #expect(PrebolusTimerRules.isMealBolus(bolusUnits: 4, carbs: 40, carbDate: now, referenceDate: now))
    }

    @Test("A bolus without carbs is a correction") func bolusOnly() {
        #expect(!PrebolusTimerRules.isMealBolus(bolusUnits: 2, carbs: 0, carbDate: now, referenceDate: now))
    }

    @Test("Carbs without a bolus start nothing") func carbsOnly() {
        #expect(!PrebolusTimerRules.isMealBolus(bolusUnits: 0, carbs: 30, carbDate: now, referenceDate: now))
    }

    @Test("Carbs logged retrospectively start nothing") func backdatedCarbs() {
        let fifteenMinutesAgo = now.addingTimeInterval(-15 * 60)
        #expect(!PrebolusTimerRules.isMealBolus(
            bolusUnits: 4,
            carbs: 40,
            carbDate: fifteenMinutesAgo,
            referenceDate: now
        ))
    }

    @Test("Carbs dated a little earlier or in the future still count") func nearOrFutureCarbs() {
        #expect(PrebolusTimerRules.isMealBolus(
            bolusUnits: 4,
            carbs: 40,
            carbDate: now.addingTimeInterval(-4 * 60),
            referenceDate: now
        ))
        #expect(PrebolusTimerRules.isMealBolus(
            bolusUnits: 4,
            carbs: 40,
            carbDate: now.addingTimeInterval(20 * 60),
            referenceDate: now
        ))
    }

    // MARK: - Countdown

    @Test("Clock reads 15:00 at the start and 00:00 at the end") func clock() {
        let r = run()
        #expect(PrebolusTimerRules.clockString(r.remaining(at: now)) == "15:00")
        #expect(PrebolusTimerRules.clockString(r.remaining(at: now.addingTimeInterval(216))) == "11:24")
        #expect(PrebolusTimerRules.clockString(r.remaining(at: now.addingTimeInterval(899.5))) == "00:01")
        #expect(PrebolusTimerRules.clockString(r.remaining(at: now.addingTimeInterval(1000))) == "00:00")
    }

    @Test("Bar shrinks from full to empty") func fraction() {
        let r = run(minutes: 10)
        #expect(r.remainingFraction(at: now) == 1)
        #expect(r.remainingFraction(at: now.addingTimeInterval(300)) == 0.5)
        #expect(r.remainingFraction(at: now.addingTimeInterval(900)) == 0)
    }

    @Test("Timer length stays within 5 to 45 minutes") func clamp() {
        #expect(PrebolusTimerRules.clampedMinutes(1) == 5)
        #expect(PrebolusTimerRules.clampedMinutes(15) == 15)
        #expect(PrebolusTimerRules.clampedMinutes(90) == 45)
    }

    // MARK: - Lock Screen countdown

    private func liveState(minutes: Int = 15, remaining: TimeInterval) -> PrebolusTimerAttributes.ContentState {
        let end = now.addingTimeInterval(remaining)
        return .init(startDate: end.addingTimeInterval(TimeInterval(-minutes * 60)), endDate: end, at: now)
    }

    @Test("Countdown has room for two minute digits until it reads 9:59") func minuteDigits() {
        #expect(liveState(remaining: 900).hasTwoMinuteDigits)
        #expect(liveState(remaining: 600).hasTwoMinuteDigits)
        #expect(!liveState(remaining: 599).hasTwoMinuteDigits)
        #expect(!liveState(minutes: 5, remaining: 300).hasTwoMinuteDigits)
    }

    @Test("A countdown still delivering holds at the full length") func digitsWhileDelivering() {
        let start = now.addingTimeInterval(90)
        let state = PrebolusTimerAttributes.ContentState(startDate: start, endDate: start.addingTimeInterval(300), at: now)
        #expect(!state.hasTwoMinuteDigits)
    }

    @Test("Going stale narrows a two-digit countdown, and finishes a single-digit one") func staleStages() {
        let long = liveState(remaining: 900)
        #expect(long.staleDate == now.addingTimeInterval(900 - 599))
        #expect(long.showsTwoMinuteDigits(isStale: false))
        #expect(!long.showsTwoMinuteDigits(isStale: true))
        #expect(!long.isFinished(isStale: true))

        let short = liveState(remaining: 300)
        #expect(short.staleDate == now.addingTimeInterval(300))
        #expect(!short.isFinished(isStale: false))
        #expect(short.isFinished(isStale: true))
    }

    // MARK: - Bolus completion while Trio is asleep

    @Test("Completion noticed late (phone locked) counts from the pump's end time") func lateCompletion() {
        let expected = now
        let noticed = now.addingTimeInterval(4 * 60)
        #expect(PrebolusTimerRules.deliveryEnd(expected: expected, observedCompleteAt: noticed) == expected)
    }

    @Test("Completion noticed on time counts from when it was seen") func promptCompletion() {
        let noticed = now.addingTimeInterval(2)
        #expect(PrebolusTimerRules.deliveryEnd(expected: now, observedCompleteAt: noticed) == noticed)
        let early = now.addingTimeInterval(-5)
        #expect(PrebolusTimerRules.deliveryEnd(expected: now, observedCompleteAt: early) == early)
    }

    @Test("Before the bolus finishes the countdown holds at the full length") func holdsUntilDelivered() {
        var r = run()
        r.startDate = now.addingTimeInterval(90) // pump still delivering for 90 s
        #expect(PrebolusTimerRules.clockString(r.remaining(at: now)) == "15:00")
        #expect(r.remainingFraction(at: now) == 1)
        #expect(PrebolusTimerRules.clockString(r.remaining(at: now.addingTimeInterval(90 + 60))) == "14:00")
    }

    @Test("Progress stopping at the pump's end time means delivered, not interrupted") func progressStopsAtEnd() {
        // Omnipod reports "no bolus" as soon as the end time passes, often before its progress ticker reports 100 %
        #expect(PrebolusTimerRules.progressStoppedMeansDelivered(expectedEnd: now, at: now.addingTimeInterval(4)))
        #expect(PrebolusTimerRules.progressStoppedMeansDelivered(expectedEnd: now, at: now.addingTimeInterval(600)))
        #expect(PrebolusTimerRules.progressStoppedMeansDelivered(expectedEnd: now, at: now.addingTimeInterval(-3)))
    }

    @Test("Progress stopping well before the end means the bolus was interrupted") func progressStopsEarly() {
        #expect(!PrebolusTimerRules.progressStoppedMeansDelivered(expectedEnd: now, at: now.addingTimeInterval(-30)))
    }

    // MARK: - Nightscout log

    @Test("Finished timer log") func finishedLog() {
        #expect(
            PrebolusTimerRules.logNote(for: run(), outcome: .finished)
                == "Pre-bolus timer finished after 15 min | bolus 4.5 U | carbs 45 g | via iPhone"
        )
    }

    @Test("Cancelled timer log records when") func cancelledLog() {
        let note = PrebolusTimerRules.logNote(
            for: run(),
            outcome: .cancelled(at: now.addingTimeInterval(372), reason: .user)
        )
        #expect(note == "Pre-bolus timer cancelled at 06:12 of 15 min, 08:48 remaining | bolus 4.5 U | carbs 45 g | via iPhone")
    }

    @Test("Turning the timer off is logged as such") func turnedOffLog() {
        let note = PrebolusTimerRules.logNote(
            for: run(),
            outcome: .cancelled(at: now.addingTimeInterval(60), reason: .turnedOff)
        )
        #expect(note.hasPrefix("Pre-bolus timer cancelled at 01:00 of 15 min (timer turned off), 14:00 remaining"))
    }

    @Test("Elapsed and remaining add up to the length at a fractional second") func fractionalCancel() {
        let note = PrebolusTimerRules.logNote(
            for: run(),
            outcome: .cancelled(at: now.addingTimeInterval(211.6), reason: .user)
        )
        #expect(note.contains("cancelled at 03:31 of 15 min, 11:29 remaining"))
    }

    @Test("A running timer survives encoding, as it does across a relaunch") func persistence() throws {
        let r = run()
        let decoded = try JSONDecoder().decode(PrebolusTimerRun.self, from: JSONEncoder().encode(r))
        #expect(decoded == r)
        #expect(decoded.endDate == now.addingTimeInterval(900))
    }

    @Test("Old settings files get the timer on at 15 minutes") func settingsDefaults() throws {
        let settings = try JSONDecoder().decode(TrioSettings.self, from: Data("{}".utf8))
        #expect(settings.prebolusTimerEnabled)
        #expect(settings.prebolusTimerMinutes == 15)
        #expect(settings.prebolusTimerLiveActivity)
        #expect(settings.prebolusTimerPlaysSound)
        #expect(settings.prebolusTimerSound.isEmpty)
    }
}
