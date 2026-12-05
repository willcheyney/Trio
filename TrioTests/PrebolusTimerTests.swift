import Foundation
import Testing

@testable import Trio

@Suite("Pre-bolus timer rules") struct PrebolusTimerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func run(minutes: Int = 15) -> PrebolusTimerRun {
        PrebolusTimerRun(
            id: UUID(),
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
    }
}
