import ActivityKit
import Combine
import Foundation
import Swinject
import UIKit
import UserNotifications

extension Foundation.Notification.Name {
    /// Posted by `APSManager` once the pump has accepted a manual (non-SMB) bolus.
    static let trioManualBolusEnacted = Foundation.Notification.Name("trioManualBolusEnacted")
    /// Posted by `APSManager` when a manual bolus could not be enacted.
    static let trioManualBolusFailed = Foundation.Notification.Name("trioManualBolusFailed")
    /// Posted by `APSManager` as soon as a bolus cancel is requested, before the pump answers.
    static let trioBolusCancelRequested = Foundation.Notification.Name("trioBolusCancelRequested")
    /// Posted when the pre-bolus Live Activity, Dynamic Island or notification opens Trio.
    static let trioOpenHomeTab = Foundation.Notification.Name("trioOpenHomeTab")
}

/// Counts down a pre-bolus timer after a meal bolus (a bolus entered with carbs) finishes delivering.
///
/// Rules agreed with the user (2026-12-05):
/// - Only a manual pump bolus with carbs in the same entry, from the Treatments screen, a Quick Pick or the
///   Apple Watch. No timer for corrections, SMBs, carbs on their own, logged (external) insulin, Shortcuts
///   or Nightscout remote commands, or carbs dated in the past.
/// - The timer starts when the bolus finishes, even if Trio is asleep in the background then (the user boluses
///   and locks the phone). So as soon as the pump accepts the bolus, the countdown is handed to iOS (the
///   notification and the Live Activity), set to begin at the pump's own delivery end time. A cancelled or
///   failed bolus withdraws it before it begins.
/// - A meal bolus while a timer is running doesn't restart it.
/// - It ends when it reaches zero (one standard notification) or is cancelled in the app.
/// - Each timer is logged to Nightscout as a note dated when it started.
@MainActor final class PrebolusTimerManager: Injectable, SettingsObserver {
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var apsManager: APSManager!
    @Injected() private var nightscoutManager: NightscoutManager!
    @Injected() private var broadcaster: Broadcaster!

    /// The running timer, nil when none. Read on the main thread; subscribe from anywhere.
    nonisolated let runSubject = CurrentValueSubject<PrebolusTimerRun?, Never>(nil)

    private(set) var run: PrebolusTimerRun? {
        get { runSubject.value }
        set { runSubject.send(newValue) }
    }

    /// Armed just before `enactBolus`; waits for the pump to accept it.
    private struct Armed {
        let meal: PrebolusMealBolus
        let at: Date
    }

    private var armed: Armed?
    /// While a timer's bolus is still delivering: whether a progress report below 100 % has been seen.
    private var sawDeliveryProgress = false
    private var finishTimer: Timer?
    private var lifetime = Set<AnyCancellable>()
    private let defaults: UserDefaults

    private static let runKey = "prebolusTimer.run"
    private static let unsentLogKey = "prebolusTimer.unsentLog"
    private static let notificationID = "trio.prebolusTimer.finished"
    /// How long an armed bolus may wait for the pump to accept it.
    private static let armedLifetime: TimeInterval = 2 * 60
    /// A bolus at or above this fraction delivered counts as complete.
    private static let completeFraction: Decimal = 0.995

    init(resolver: Resolver, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        injectServices(resolver)
        run = Self.loadRun(from: defaults)
        broadcaster.register(SettingsObserver.self, observer: self)
        subscribe()
        if !isEnabled, run != nil {
            cancel(reason: .turnedOff)
        }
        refresh()
        // a timer that outlived a relaunch keeps counting from its saved start
        if let run { scheduleFinishTimer(for: run) }
    }

    private var isEnabled: Bool { settingsManager.settings.prebolusTimerEnabled }
    private var showsLiveActivity: Bool { settingsManager.settings.prebolusTimerLiveActivity }

    private var configuredMinutes: Int {
        PrebolusTimerRules.clampedMinutes(settingsManager.settings.prebolusTimerMinutes)
    }

    // MARK: - Arming

    /// Call right before enacting a pump bolus. Does nothing unless the entry is a meal bolus, the timer is
    /// switched on and no timer is already running.
    func armMealBolus(
        bolusUnits: Decimal,
        carbs: Decimal,
        carbDate: Date,
        referenceDate: Date = Date(),
        source: PrebolusTimerSource
    ) {
        guard isEnabled else { return }
        guard PrebolusTimerRules.isMealBolus(
            bolusUnits: bolusUnits,
            carbs: carbs,
            carbDate: carbDate,
            referenceDate: referenceDate
        ) else {
            debug(.service, "Pre-bolus timer: not a meal bolus (\(bolusUnits) U, \(carbs) g at \(carbDate))")
            return
        }
        refresh()
        guard run == nil else {
            debug(.service, "Pre-bolus timer: already running, meal bolus doesn't restart it")
            return
        }
        armed = Armed(meal: PrebolusMealBolus(bolusUnits: bolusUnits, carbs: carbs, source: source), at: Date())
        debug(.service, "Pre-bolus timer: armed for \(bolusUnits) U with \(carbs) g via \(source.rawValue)")
        // iOS only lets Trio start a Live Activity while it is on screen. The pump accepts the bolus a few
        // seconds later, often after the phone is locked, so start it now, held at the full length until the
        // bolus is expected to finish; the pump's own times then update it, which iOS allows in the background.
        let expectedEnd = estimatedDeliveryEnd(units: bolusUnits)
        startLiveActivity(
            state: PrebolusTimerAttributes.ContentState(
                startDate: expectedEnd,
                endDate: expectedEnd.addingTimeInterval(TimeInterval(configuredMinutes * 60))
            ),
            durationMinutes: configuredMinutes
        )
    }

    // MARK: - Bolus signals

    private func subscribe() {
        let center = Foundation.NotificationCenter.default

        center.publisher(for: .trioManualBolusEnacted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.manualBolusEnacted() }
            .store(in: &lifetime)

        center.publisher(for: .trioManualBolusFailed)
            .merge(with: center.publisher(for: .trioBolusCancelRequested))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let why = note.name == .trioManualBolusFailed ? "failed" : "cancelled"
                self?.mealBolusDidNotComplete(why)
            }
            .store(in: &lifetime)

        apsManager.bolusProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] progress in self?.bolusProgressChanged(progress) }
            .store(in: &lifetime)

        // Trio runs in the background for the CGM and pump, so each loop is a chance to finish an overdue
        // timer and retry the log even when the app isn't open.
        apsManager.lastLoopDateSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &lifetime)

        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.refresh()
                // iOS only lets an app start a Live Activity in the foreground, so a timer that began while
                // Trio was in the background (a bolus from the watch, say) gets its Live Activity now.
                if let run = self.run, Date() < run.endDate { self.startLiveActivity(for: run) }
            }
            .store(in: &lifetime)
    }

    /// The pump accepted the meal bolus. Hand the countdown to iOS now, while Trio is certainly awake, set to
    /// begin when the pump says delivery will end. If Trio is then suspended, iOS still starts the countdown
    /// on time and posts the notification on time.
    private func manualBolusEnacted() {
        guard let pendingMeal = armed else { return }
        armed = nil
        guard Date().timeIntervalSince(pendingMeal.at) <= Self.armedLifetime, isEnabled, run == nil else { return }

        let deliveryEnd = pumpDeliveryEnd() ?? estimatedDeliveryEnd(units: pendingMeal.meal.bolusUnits)
        let newRun = PrebolusTimerRun(
            id: UUID(),
            startDate: deliveryEnd,
            durationMinutes: configuredMinutes,
            bolusUnits: pendingMeal.meal.bolusUnits,
            carbs: pendingMeal.meal.carbs,
            source: pendingMeal.meal.source,
            deliveryConfirmed: false
        )
        sawDeliveryProgress = false
        run = newRun
        saveRun()
        scheduleFinishNotification(for: newRun)
        scheduleFinishTimer(for: newRun)
        // moves the Live Activity started at arming onto the pump's times (or starts one, if Trio is on screen)
        updateLiveActivity(for: newRun)
        debug(
            .service,
            "Pre-bolus timer: \(newRun.durationMinutes) min, starts when delivery ends at \(deliveryEnd)"
        )
    }

    /// When the pump says the bolus in progress will finish. Omnipod's progress bar is computed from this same
    /// date, so it is exactly when the progress bar reaches 100 %.
    private func pumpDeliveryEnd() -> Date? {
        guard let status = apsManager.pumpManager?.status,
              case let .inProgress(dose) = status.bolusState
        else { return nil }
        return dose.endDate
    }

    private func estimatedDeliveryEnd(units: Decimal) -> Date {
        let seconds = apsManager.pumpManager?
            .estimatedDuration(toBolus: NSDecimalNumber(decimal: units).doubleValue)
            // Omnipod's rate, 1.5 U a minute, if no pump answers
            ?? NSDecimalNumber(decimal: units).doubleValue * 40
        return Date().addingTimeInterval(seconds)
    }

    private func mealBolusDidNotComplete(_ why: String) {
        if armed != nil {
            debug(.service, "Pre-bolus timer: bolus \(why), no timer")
            armed = nil
            if run == nil { endLiveActivities() }
        }
        // only a timer whose own bolus is still delivering; a correction bolus later never touches a running timer
        if let current = run, !current.deliveryConfirmed {
            debug(.service, "Pre-bolus timer: bolus \(why) before it finished, timer withdrawn")
            withdraw()
        }
    }

    private func bolusProgressChanged(_ progress: Decimal?) {
        guard let current = run, !current.deliveryConfirmed else { return }

        guard let progress else {
            // The reporter went away. At or after the pump's end time the bolus finished (Omnipod says "no bolus"
            // once the end passes, often before the ticker reports 100 %); well before it, delivery was interrupted.
            let now = Date()
            if PrebolusTimerRules.progressStoppedMeansDelivered(expectedEnd: current.startDate, at: now) {
                confirmDelivery(endedAt: PrebolusTimerRules.deliveryEnd(expected: current.startDate, observedCompleteAt: now))
            } else if sawDeliveryProgress {
                debug(.service, "Pre-bolus timer: bolus ended before completing, timer withdrawn")
                withdraw()
            }
            return
        }

        if progress >= Self.completeFraction {
            let end = PrebolusTimerRules.deliveryEnd(expected: current.startDate, observedCompleteAt: Date())
            confirmDelivery(endedAt: end)
            return
        }

        sawDeliveryProgress = true
        // keep following the pump's own end time while it delivers
        if let pumpEnd = pumpDeliveryEnd(), abs(pumpEnd.timeIntervalSince(current.startDate)) >= 1 {
            reschedule(startDate: pumpEnd)
        }
    }

    private func confirmDelivery(endedAt end: Date) {
        guard var current = run else { return }
        current.deliveryConfirmed = true
        run = current
        saveRun()
        if abs(end.timeIntervalSince(current.startDate)) >= 1 {
            reschedule(startDate: end)
        }
        debug(.service, "Pre-bolus timer: bolus delivered, counting down from \(end)")
    }

    private func reschedule(startDate: Date) {
        guard var current = run else { return }
        current.startDate = startDate
        run = current
        saveRun()
        scheduleFinishNotification(for: current)
        scheduleFinishTimer(for: current)
        updateLiveActivity(for: current)
    }

    /// A timer whose bolus never completed: removed without a log entry, since no timer really ran.
    private func withdraw() {
        run = nil
        saveRun()
        sawDeliveryProgress = false
        finishTimer?.invalidate()
        finishTimer = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        endLiveActivities()
    }

    /// The X on the Home tab, or the setting being switched off.
    func cancel(reason: PrebolusTimerCancelReason = .user) {
        guard let current = run else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        end(current, outcome: .cancelled(at: Date(), reason: reason))
    }

    /// Finishes the timer if it is due. Safe to call at any time.
    func refresh() {
        if let pendingMeal = armed, Date().timeIntervalSince(pendingMeal.at) > Self.armedLifetime {
            armed = nil
        }
        // a Live Activity from a bolus the pump never took, or left over from before a relaunch
        if run == nil, armed == nil,
           Activity<PrebolusTimerAttributes>.activities.contains(where: { $0.activityState != .ended && $0.activityState != .dismissed })
        {
            endLiveActivities()
        }
        if let current = run, Date() >= current.endDate {
            end(current, outcome: .finished)
        }
        flushLog()
    }

    private func end(_ current: PrebolusTimerRun, outcome: PrebolusTimerOutcome) {
        run = nil
        saveRun()
        finishTimer?.invalidate()
        finishTimer = nil
        endLiveActivities()
        queueLog(PrebolusTimerLogEntry(
            date: current.startDate,
            note: PrebolusTimerRules.logNote(for: current, outcome: outcome)
        ))
        debug(.service, "Pre-bolus timer: ended, \(outcome)")
        if outcome == .finished { logNotificationDelivery() }
    }

    /// For diagnosing a missing end notification: was it delivered, is it still waiting, or is it gone?
    private func logNotificationDelivery() {
        let center = UNUserNotificationCenter.current()
        let id = Self.notificationID
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            center.getDeliveredNotifications { delivered in
                center.getPendingNotificationRequests { pending in
                    debug(
                        .service,
                        "Pre-bolus timer: end notification delivered: \(delivered.contains { $0.request.identifier == id }), "
                            + "still pending: \(pending.contains { $0.identifier == id })"
                    )
                }
            }
        }
    }

    private func scheduleFinishTimer(for run: PrebolusTimerRun) {
        finishTimer?.invalidate()
        let timer = Timer(fire: run.endDate, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        finishTimer = timer
    }

    // MARK: - Notification

    private func scheduleFinishNotification(for run: PrebolusTimerRun) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Pre-bolus timer finished", comment: "Pre-bolus timer notification title")
        content.body = String(
            localized: "Your \(run.durationMinutes) min pre-bolus timer is up.",
            comment: "Pre-bolus timer notification body; the placeholder is the timer length in minutes"
        )
        content.sound = .default
        content.userInfo = ["prebolusTimer": true]

        let interval = max(run.endDate.timeIntervalSinceNow, 1)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        let request = UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: trigger)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        let fireDate = run.endDate
        center.add(request) { error in
            if let error {
                warning(.service, "Pre-bolus timer: notification not scheduled: \(error.localizedDescription)")
                return
            }
            center.getNotificationSettings { settings in
                debug(
                    .service,
                    "Pre-bolus timer: notification set for \(fireDate); authorization \(settings.authorizationStatus.rawValue), "
                        + "alerts \(settings.alertSetting.rawValue), lock screen \(settings.lockScreenSetting.rawValue), "
                        + "sound \(settings.soundSetting.rawValue)"
                )
            }
        }
    }

    // MARK: - Live Activity

    private func startLiveActivity(for run: PrebolusTimerRun) {
        startLiveActivity(
            state: PrebolusTimerAttributes.ContentState(startDate: run.startDate, endDate: run.endDate),
            durationMinutes: run.durationMinutes
        )
    }

    private func startLiveActivity(state: PrebolusTimerAttributes.ContentState, durationMinutes: Int) {
        guard showsLiveActivity, ActivityAuthorizationInfo().areActivitiesEnabled, Date() < state.endDate else { return }
        guard UIApplication.shared.applicationState == .active else {
            debug(.service, "Pre-bolus timer: in the background, Live Activity waits for Trio to open")
            return
        }
        let existing = Activity<PrebolusTimerAttributes>.activities
        if existing.contains(where: { $0.content.state == state && $0.activityState == .active }) { return }
        for activity in existing {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        do {
            _ = try Activity.request(
                attributes: PrebolusTimerAttributes(durationMinutes: durationMinutes),
                content: ActivityContent(state: state, staleDate: state.endDate),
                pushType: nil
            )
        } catch {
            warning(.service, "Pre-bolus timer: Live Activity not started: \(error.localizedDescription)")
        }
    }

    /// Moves the Live Activity's countdown to the timer's current dates. Allowed from the background.
    private func updateLiveActivity(for run: PrebolusTimerRun) {
        guard showsLiveActivity else {
            endLiveActivities()
            return
        }
        let state = PrebolusTimerAttributes.ContentState(startDate: run.startDate, endDate: run.endDate)
        let activities = Activity<PrebolusTimerAttributes>.activities
        guard !activities.isEmpty else {
            startLiveActivity(for: run)
            return
        }
        for activity in activities {
            Task { await activity.update(ActivityContent(state: state, staleDate: run.endDate)) }
        }
    }

    private func endLiveActivities() {
        for activity in Activity<PrebolusTimerAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: - Settings

    nonisolated func settingsDidChange(_ settings: TrioSettings) {
        Task { @MainActor in
            guard !settings.prebolusTimerEnabled else {
                // the Live Activity switch (Notifications > Live Activity), separate from Trio's glucose one
                if !settings.prebolusTimerLiveActivity {
                    self.endLiveActivities()
                } else if let run = self.run, Date() < run.endDate {
                    self.startLiveActivity(for: run)
                }
                return
            }
            self.armed = nil
            if let current = self.run, !current.deliveryConfirmed {
                self.withdraw()
            } else {
                self.cancel(reason: .turnedOff)
            }
        }
    }

    // MARK: - Persistence

    private static func loadRun(from defaults: UserDefaults) -> PrebolusTimerRun? {
        guard let data = defaults.data(forKey: runKey) else { return nil }
        return try? JSONDecoder().decode(PrebolusTimerRun.self, from: data)
    }

    private func saveRun() {
        if let run, let data = try? JSONEncoder().encode(run) {
            defaults.set(data, forKey: Self.runKey)
        } else {
            defaults.removeObject(forKey: Self.runKey)
        }
    }

    // MARK: - Nightscout log

    private var unsentLog: [PrebolusTimerLogEntry] {
        get {
            guard let data = defaults.data(forKey: Self.unsentLogKey) else { return [] }
            return (try? JSONDecoder().decode([PrebolusTimerLogEntry].self, from: data)) ?? []
        }
        set {
            // keep the newest 200 if Nightscout stays unreachable for a long time
            let capped = Array(newValue.suffix(200))
            if capped.isEmpty {
                defaults.removeObject(forKey: Self.unsentLogKey)
            } else if let data = try? JSONEncoder().encode(capped) {
                defaults.set(data, forKey: Self.unsentLogKey)
            }
        }
    }

    private var isFlushing = false

    private func queueLog(_ entry: PrebolusTimerLogEntry) {
        debug(.service, "Pre-bolus timer log: \(entry.note)")
        unsentLog.append(entry)
        flushLog()
    }

    private func flushLog() {
        guard !isFlushing, !unsentLog.isEmpty else { return }
        isFlushing = true
        Task { @MainActor in
            defer { self.isFlushing = false }
            for entry in self.unsentLog {
                guard await self.nightscoutManager.uploadNoteTreatment(note: entry.note, date: entry.date) else {
                    return
                }
                self.unsentLog.removeAll { $0 == entry }
            }
        }
    }
}
