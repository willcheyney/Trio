import Foundation
import LoopKit
import Swinject

#if canImport(AlarmKit)
    import AlarmKit
#endif

struct PendingMealTimeReminder: Equatable, Codable {
    var fireDate: Date
    /// When the countdown starts: once the bolus has finished delivering. Nil for one saved before this was kept.
    var startDate: Date?
    var carbs: Decimal
    var bolusAmount: Decimal
    /// The AlarmKit alarm backing this reminder (iOS 26+ path only), persisted so a cancel
    /// after an app restart can still reach it.
    var alarmID: UUID?
}

protocol MealTimeReminderService: AnyObject {
    func requestAuthorization() async

    /// Schedules the reminder for `leadTime` after `countdownStart`, when a bolus finishes delivering; until
    /// then its countdown holds at `leadTime`. A start already passed counts from now.
    @discardableResult func scheduleEatReminder(
        after leadTime: TimeInterval,
        countingFrom countdownStart: Date,
        carbs: Decimal,
        bolusAmount: Decimal
    ) async -> Bool

    @MainActor func cancelPendingReminders()

    @MainActor var pendingReminder: PendingMealTimeReminder? { get }
}

@Observable final class BaseMealTimeReminderService: MealTimeReminderService, Injectable {
    @ObservationIgnored @Injected() private var trioAlertManager: TrioAlertManager!
    @ObservationIgnored @Injected() private var nightscoutManager: NightscoutManager!
    @ObservationIgnored @Injected() private var settingsManager: SettingsManager!
    @MainActor @ObservationIgnored private lazy var nightscoutLog = MealTimeReminderNightscoutLog { [weak self] note, date in
        await self?.nightscoutManager.uploadNoteTreatment(note: note, date: date) ?? false
    }

    private static let pendingReminderDefaultsKey = "Trio.mealTimeReminderPending"

    /// LoopKit alert identifier for the pre-iOS 26 path.
    private static let alertIdentifier = Alert.Identifier.mealTimeReminderEat

    @MainActor private(set) var pendingReminder: PendingMealTimeReminder?

    @ObservationIgnored private var expiryTask: Task<Void, Never>?

    /// The AlarmKit alarm this service scheduled, so cancel never touches foreign alarms (e.g.
    /// the critical safety alarms that share `AlarmManager.shared`).
    @MainActor private var scheduledAlarmID: UUID? { pendingReminder?.alarmID }

    init(resolver: Resolver) {
        injectServices(resolver)
        Task {
            await restorePendingReminder()
            await nightscoutLog.flush()
        }
    }

    func requestAuthorization() async {
        #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                let manager = AlarmManager.shared
                if manager.authorizationState == .notDetermined {
                    _ = try? await manager.requestAuthorization()
                }
            }
        #endif
    }

    @discardableResult func scheduleEatReminder(
        after leadTime: TimeInterval,
        countingFrom countdownStart: Date,
        carbs: Decimal,
        bolusAmount: Decimal
    ) async -> Bool {
        guard leadTime > 0 else { return false }

        await cancelPendingReminders()

        let startDate = max(countdownStart, Date())
        let fireDate = startDate.addingTimeInterval(leadTime)

        #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                if let alarmID = await scheduleAlarm(
                    fireDate: fireDate,
                    countdownStart: startDate,
                    carbs: carbs,
                    bolusAmount: bolusAmount
                ) {
                    await setPendingReminder(PendingMealTimeReminder(
                        fireDate: fireDate,
                        startDate: startDate,
                        carbs: carbs,
                        bolusAmount: bolusAmount,
                        alarmID: alarmID
                    ))
                    return true
                }
                // Fall through to a LoopKit alert so the user still gets told when to eat.
            }
        #endif

        issueEatAlert(fireDate: fireDate, carbs: carbs, bolusAmount: bolusAmount)
        await setPendingReminder(PendingMealTimeReminder(
            fireDate: fireDate,
            startDate: startDate,
            carbs: carbs,
            bolusAmount: bolusAmount,
            alarmID: nil
        ))
        return true
    }

    @MainActor func cancelPendingReminders() {
        if let reminder = pendingReminder {
            let now = Date()
            if now < reminder.fireDate {
                nightscoutLog.reminderCancelled(reminder, at: now)
            } else {
                nightscoutLog.reminderFinished(reminder)
            }
        }
        // Must run before setPendingReminder(nil), which is what scheduledAlarmID mirrors.
        #if canImport(AlarmKit)
            if #available(iOS 26.0, *), let alarmID = scheduledAlarmID {
                // cancel clears a scheduled or counting-down alarm; an already alerting one
                // rejects cancel and needs stop instead.
                do {
                    try AlarmManager.shared.cancel(id: alarmID)
                    debug(.bolus, "Meal-time reminder alarm canceled: \(alarmID)")
                } catch {
                    do {
                        try AlarmManager.shared.stop(id: alarmID)
                        debug(.bolus, "Meal-time reminder alarm stopped: \(alarmID)")
                    } catch {
                        warning(.bolus, "Meal-time reminder alarm cancel/stop failed", error: error)
                    }
                }
            }
        #endif

        setPendingReminder(nil)

        trioAlertManager.retractAlert(identifier: Self.alertIdentifier)
    }

    // MARK: - Pending-reminder state (in-app banner)

    @MainActor private func setPendingReminder(_ reminder: PendingMealTimeReminder?) {
        expiryTask?.cancel()
        expiryTask = nil
        pendingReminder = reminder

        guard let reminder else {
            UserDefaults.standard.removeObject(forKey: Self.pendingReminderDefaultsKey)
            return
        }

        UserDefaults.standard.set(try? JSONEncoder().encode(reminder), forKey: Self.pendingReminderDefaultsKey)

        expiryTask = Task { [weak self] in
            let delay = reminder.fireDate.timeIntervalSinceNow
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.pendingReminder == reminder else { return }
                self.nightscoutLog.reminderFinished(reminder)
                self.setPendingReminder(nil)
            }
        }
    }

    /// Reloads the persisted reminder after a cold start, dropping it if it already fired.
    @MainActor private func restorePendingReminder() {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingReminderDefaultsKey),
              let reminder = try? JSONDecoder().decode(PendingMealTimeReminder.self, from: data)
        else { return }

        guard reminder.fireDate > Date() else {
            UserDefaults.standard.removeObject(forKey: Self.pendingReminderDefaultsKey)
            nightscoutLog.reminderFinished(reminder)
            return
        }

        setPendingReminder(reminder)
        debug(
            .bolus,
            "Meal-time reminder restored: fires at \(reminder.fireDate), alarmID \(reminder.alarmID?.uuidString ?? "none")"
        )

        #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                let alarmCount = (try? AlarmManager.shared.alarms.count) ?? 0
                debug(.bolus, "Meal-time reminder sees \(alarmCount) system alarm(s)")
            }
        #endif
    }

    // MARK: - AlarmKit (iOS 26+)

    #if canImport(AlarmKit)
        /// An alarm at `fireDate`, set now so it goes off with Trio suspended. With the reminder's Live Activity on
        /// it counts down from `countdownStart`, and the system brings up the Live Activity only then, already
        /// counting: a widget can't be relied on to redraw a held countdown when the hold ends. Otherwise it shows
        /// nothing until it goes off.
        @available(iOS 26.0, *) private func scheduleAlarm(
            fireDate: Date,
            countdownStart: Date,
            carbs: Decimal,
            bolusAmount: Decimal
        ) async -> UUID? {
            let manager = AlarmManager.shared

            var authorization = manager.authorizationState
            if authorization == .notDetermined {
                authorization = (try? await manager.requestAuthorization()) ?? .denied
            }
            guard authorization == .authorized else {
                debug(.bolus, "Meal-time reminder alarm not scheduled: AlarmKit authorization is \(authorization)")
                return nil
            }

            let showsCountdown = settingsManager.settings.mealTimeReminderLiveActivity
            let presentation = AlarmPresentation(
                alert: makeAlert(),
                countdown: showsCountdown ? AlarmPresentation.Countdown(title: "Time to eat in") : nil
            )

            let attributes = AlarmAttributes<MealTimeReminderMetadata>(
                presentation: presentation,
                metadata: MealTimeReminderMetadata(
                    carbs: NSDecimalNumber(decimal: carbs).doubleValue,
                    bolusAmount: NSDecimalNumber(decimal: bolusAmount).doubleValue
                ),
                tintColor: MealTimeReminderStyle.tint
            )

            let configuration: AlarmManager.AlarmConfiguration<MealTimeReminderMetadata>
            if !showsCountdown {
                configuration = .alarm(schedule: .fixed(fireDate), attributes: attributes, sound: .default)
            } else if countdownStart.timeIntervalSinceNow < 1 {
                configuration = .timer(duration: max(fireDate.timeIntervalSinceNow, 1), attributes: attributes, sound: .default)
            } else {
                // The scheduled date is when the countdown starts (seen on the simulator: the alarm stays scheduled
                // until then, counts down for the pre-alert duration, then goes off).
                configuration = AlarmManager.AlarmConfiguration(
                    countdownDuration: Alarm.CountdownDuration(
                        preAlert: fireDate.timeIntervalSince(countdownStart),
                        postAlert: nil
                    ),
                    schedule: .fixed(countdownStart),
                    attributes: attributes,
                    sound: .default
                )
            }

            do {
                let alarmID = UUID()
                _ = try await manager.schedule(id: alarmID, configuration: configuration)
                debug(.bolus, "Meal-time reminder alarm scheduled: counts down from \(countdownStart), fires at \(fireDate)")
                return alarmID
            } catch {
                warning(.bolus, "Failed to schedule meal-time reminder alarm", error: error)
                return nil
            }
        }

        /// `AlarmPresentation.Alert`'s initializer without a stop button is iOS 26.1+; on 26.0 we have to
        /// supply one even though the system no longer renders it.
        @available(iOS 26.0, *) private func makeAlert() -> AlarmPresentation.Alert {
            let title: LocalizedStringResource = "Time to eat"

            if #available(iOS 26.1, *) {
                return AlarmPresentation.Alert(title: title)
            } else {
                return AlarmPresentation.Alert(
                    title: title,
                    stopButton: AlarmButton(
                        text: "Eating now",
                        textColor: .white,
                        systemImageName: "fork.knife"
                    )
                )
            }
        }
    #endif

    // MARK: - LoopKit alert (pre-iOS 26)

    /// Routes the reminder through Trio's alert pipeline: an in-app banner while the app is
    /// open, a time-sensitive notification otherwise. Cancellation goes through
    /// `retractAlert`, which also resets the throttler so an immediate re-issue isn't dropped.
    private func issueEatAlert(fireDate: Date, carbs: Decimal, bolusAmount: Decimal) {
        let content = Alert.Content(
            title: String(localized: "Meal-Time Reminder"),
            body: Self.reminderBody(carbs: carbs, bolusAmount: bolusAmount),
            acknowledgeActionButtonLabel: String(localized: "OK")
        )
        let alert = Alert(
            identifier: Self.alertIdentifier,
            foregroundContent: content,
            backgroundContent: content,
            trigger: .delayed(interval: max(fireDate.timeIntervalSinceNow, 1)),
            interruptionLevel: .timeSensitive,
            sound: .sound(name: "chime.caf")
        )
        trioAlertManager.issueAlert(alert)
    }

    private static func reminderBody(carbs: Decimal, bolusAmount: Decimal) -> String {
        let carbsText = Formatter.integerFormatter.string(from: carbs as NSDecimalNumber) ?? "\(carbs)"
        let bolusText = Formatter.decimalFormatterWithTwoFractionDigits
            .string(from: bolusAmount as NSDecimalNumber) ?? "\(bolusAmount)"

        switch (bolusAmount > 0, carbs > 0) {
        case (true, true):
            return String(
                localized: "Time to eat! You bolused \(bolusText) U for \(carbsText) g of carbs."
            )
        case (true, false):
            return String(localized: "Time to eat! You bolused \(bolusText) U.")
        case (false, true):
            return String(localized: "Time to eat! You logged \(carbsText) g of carbs.")
        case (false, false):
            return String(localized: "Time to eat!")
        }
    }
}

extension Alert.Identifier {
    /// Fallback alert for the pre-iOS 26 meal-time reminder. The user arms the reminder
    /// explicitly, so the alert pipeline lets it pierce the global snooze the same way
    /// critical alerts do (see `BaseTrioAlertManager.issueAlert`).
    static let mealTimeReminderEat = Alert.Identifier(
        managerIdentifier: "Trio.mealTimeReminder",
        alertIdentifier: "eatReminder"
    )
}
