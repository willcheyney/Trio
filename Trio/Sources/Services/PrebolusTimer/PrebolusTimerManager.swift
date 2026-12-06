import ActivityKit
import Combine
import Foundation
import Swinject
import UIKit
import UserNotifications

extension Foundation.Notification.Name {
    /// Posted by `APSManager` once the pump has accepted a manual bolus.
    static let trioManualBolusEnacted = Foundation.Notification.Name("trioManualBolusEnacted")
    /// Posted by `APSManager` when a manual bolus could not be enacted.
    static let trioManualBolusFailed = Foundation.Notification.Name("trioManualBolusFailed")
    /// Posted by `APSManager` when a bolus cancel is requested, before the pump answers.
    static let trioBolusCancelRequested = Foundation.Notification.Name("trioBolusCancelRequested")
    /// Posted when the pre-bolus Live Activity or notification is tapped.
    static let trioOpenHomeTab = Foundation.Notification.Name("trioOpenHomeTab")
}

/// Counts down after a meal bolus (a manual bolus entered with carbs) has been delivered.
///
/// The countdown has to start on time with the phone locked, when Trio is usually suspended. So once the pump
/// accepts the bolus, the end notification and the Live Activity are scheduled with iOS from the pump's expected
/// delivery end, and corrected as delivery progresses. A bolus that fails or is cancelled withdraws the timer.
@MainActor final class PrebolusTimerManager: Injectable, SettingsObserver {
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var deviceDataManager: DeviceDataManager!
    @Injected() private var apsManager: APSManager!
    @Injected() private var nightscoutManager: NightscoutManager!
    @Injected() private var broadcaster: Broadcaster!

    /// The running timer, or nil.
    nonisolated let runSubject = CurrentValueSubject<PrebolusTimerRun?, Never>(nil)

    private(set) var run: PrebolusTimerRun? {
        get { runSubject.value }
        set { runSubject.send(newValue) }
    }

    /// A meal bolus about to be enacted, waiting for the pump to accept it.
    private struct PendingBolus {
        let units: Decimal
        let carbs: Decimal
        let source: PrebolusTimerSource
        let armedAt: Date
    }

    private var pending: PendingBolus?
    private var sawDeliveryProgress = false
    private var finishTimer: Timer?
    private var isFlushingLog = false
    private var lifetime = Set<AnyCancellable>()
    private let defaults: UserDefaults

    private static let runKey = "prebolusTimer.run"
    private static let unsentLogKey = "prebolusTimer.unsentLog"
    private static let notificationID = "trio.prebolusTimer.finished"
    private static let testDeliverySeconds: TimeInterval = 10
    private static let pendingLifetime: TimeInterval = 2 * 60
    private static let completeFraction: Decimal = 0.995
    private static let unsentLogLimit = 200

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
        if let run { scheduleFinishTimer(for: run) }
    }

    private var isEnabled: Bool { settingsManager.settings.prebolusTimerEnabled }
    private var showsLiveActivity: Bool { settingsManager.settings.prebolusTimerLiveActivity }
    private var configuredMinutes: Int { PrebolusTimerRules.clampedMinutes(settingsManager.settings.prebolusTimerMinutes) }

    // MARK: - Public

    /// Call just before enacting a manual pump bolus. Ignored unless it is a meal bolus, the timer is on and
    /// no timer is running.
    ///
    /// - Parameter referenceDate: what `carbDate` is compared with to rule out carbs logged after the fact.
    func armMealBolus(
        bolusUnits: Decimal,
        carbs: Decimal,
        carbDate: Date,
        referenceDate: Date = Date(),
        source: PrebolusTimerSource
    ) {
        guard isEnabled,
              PrebolusTimerRules.isMealBolus(
                  bolusUnits: bolusUnits,
                  carbs: carbs,
                  carbDate: carbDate,
                  referenceDate: referenceDate
              )
        else { return }
        refresh()
        guard run == nil else { return }

        pending = PendingBolus(units: bolusUnits, carbs: carbs, source: source, armedAt: Date())
        debug(.service, "Pre-bolus timer: armed for \(bolusUnits) U, \(carbs) g via \(source.rawValue)")

        // iOS only starts a Live Activity while Trio is on screen, and the bolus finishes later, usually with the
        // phone locked. Request it now, scheduled for the end of delivery; the pump's times update it later.
        let start = estimatedDeliveryEnd(units: bolusUnits)
        startLiveActivity(
            state: .init(startDate: start, endDate: start.addingTimeInterval(TimeInterval(configuredMinutes * 60))),
            durationMinutes: configuredMinutes
        )
    }

    /// A one-minute timer without a bolus, to check the Live Activity and the notification. It starts after a
    /// short pause, as a bolus would once delivered, so the Live Activity's scheduled start can be seen. Not logged.
    func startTest() {
        guard run == nil else { return }
        begin(PrebolusTimerRun(
            startDate: Date().addingTimeInterval(Self.testDeliverySeconds),
            durationMinutes: 1,
            bolusUnits: 0,
            carbs: 0,
            source: .test
        ))
    }

    /// The X on the Home tab, or the timer being switched off.
    func cancel(reason: PrebolusTimerCancelReason = .user) {
        guard let current = run else { return }
        removeFinishNotification()
        end(current, outcome: .cancelled(at: Date(), reason: reason))
    }

    // MARK: - Bolus events

    private func subscribe() {
        let center = Foundation.NotificationCenter.default

        center.publisher(for: .trioManualBolusEnacted)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.bolusEnacted() }
            .store(in: &lifetime)

        center.publisher(for: .trioManualBolusFailed)
            .merge(with: center.publisher(for: .trioBolusCancelRequested))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.bolusDidNotComplete() }
            .store(in: &lifetime)

        apsManager.bolusProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.bolusProgressChanged($0) }
            .store(in: &lifetime)

        // Trio wakes in the background for each pump check, which lets an overdue timer end, and its Live Activity
        // clear, with the app closed. The check fires even when the loop that follows fails.
        apsManager.lastLoopDateSubject.map { _ in }
            .merge(with: deviceDataManager.recommendsLoop)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refresh() }
            .store(in: &lifetime)

        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                refresh()
                // a timer started from the background (an Apple Watch bolus) gets its Live Activity now
                if let run { updateLiveActivity(for: run) }
            }
            .store(in: &lifetime)
    }

    private func bolusEnacted() {
        guard let bolus = pending else { return }
        pending = nil
        guard isEnabled, run == nil, Date().timeIntervalSince(bolus.armedAt) <= Self.pendingLifetime else { return }

        begin(PrebolusTimerRun(
            startDate: pumpDeliveryEnd() ?? estimatedDeliveryEnd(units: bolus.units),
            durationMinutes: configuredMinutes,
            bolusUnits: bolus.units,
            carbs: bolus.carbs,
            source: bolus.source,
            deliveryConfirmed: false
        ))
    }

    private func begin(_ newRun: PrebolusTimerRun) {
        sawDeliveryProgress = false
        run = newRun
        saveRun()
        scheduleFinishNotification(for: newRun)
        scheduleFinishTimer(for: newRun)
        updateLiveActivity(for: newRun)
        debug(.service, "Pre-bolus timer: \(newRun.source.rawValue), counts down from \(newRun.startDate)")
    }

    private func bolusDidNotComplete() {
        if pending != nil {
            pending = nil
            if run == nil { endLiveActivities() }
        }
        // only a timer whose own bolus is still delivering; a later correction bolus never affects it
        if let current = run, !current.deliveryConfirmed {
            withdraw()
        }
    }

    private func bolusProgressChanged(_ progress: Decimal?) {
        guard let current = run, !current.deliveryConfirmed else { return }

        guard let progress else {
            // Omnipod reports "no bolus" once the end time passes, often before progress reaches 100 %
            if PrebolusTimerRules.progressStoppedMeansDelivered(expectedEnd: current.startDate, at: Date()) {
                confirmDelivery()
            } else if sawDeliveryProgress {
                withdraw()
            }
            return
        }

        if progress >= Self.completeFraction {
            confirmDelivery()
            return
        }

        sawDeliveryProgress = true
        if let pumpEnd = pumpDeliveryEnd(), abs(pumpEnd.timeIntervalSince(current.startDate)) >= 1 {
            reschedule(startDate: pumpEnd)
        }
    }

    private func confirmDelivery() {
        guard var current = run else { return }
        let end = PrebolusTimerRules.deliveryEnd(expected: current.startDate, observedCompleteAt: Date())
        current.deliveryConfirmed = true
        run = current
        saveRun()
        if abs(end.timeIntervalSince(current.startDate)) >= 1 {
            reschedule(startDate: end)
        }
        debug(.service, "Pre-bolus timer: bolus delivered, counting down from \(end)")
    }

    private func pumpDeliveryEnd() -> Date? {
        guard case let .inProgress(dose) = apsManager.pumpManager?.status.bolusState else { return nil }
        return dose.endDate
    }

    private func estimatedDeliveryEnd(units: Decimal) -> Date {
        let units = NSDecimalNumber(decimal: units).doubleValue
        // without a pump, Omnipod's 1.5 U/min
        let seconds = apsManager.pumpManager?.estimatedDuration(toBolus: units) ?? units * 40
        return Date().addingTimeInterval(seconds)
    }

    // MARK: - Timer lifecycle

    private func reschedule(startDate: Date) {
        guard var current = run else { return }
        current.startDate = startDate
        run = current
        saveRun()
        scheduleFinishNotification(for: current)
        scheduleFinishTimer(for: current)
        updateLiveActivity(for: current)
    }

    /// Ends the timer if it is due, clears leftovers and retries the log upload.
    private func refresh() {
        if let bolus = pending, Date().timeIntervalSince(bolus.armedAt) > Self.pendingLifetime {
            pending = nil
        }
        if run == nil, pending == nil, hasLiveActivity {
            endLiveActivities()
        }
        if let current = run {
            if Date() >= current.endDate {
                end(current, outcome: .finished)
            } else if hasLiveActivity {
                // below ten minutes this moves the stale date to the end, so the activity can read finished
                updateLiveActivity(for: current)
            }
        }
        flushLog()
    }

    /// Removes a timer whose bolus never completed. Not logged, as no timer really ran.
    private func withdraw() {
        debug(.service, "Pre-bolus timer: bolus did not complete, timer withdrawn")
        clearRun()
        removeFinishNotification()
    }

    private func end(_ current: PrebolusTimerRun, outcome: PrebolusTimerOutcome) {
        clearRun()
        guard current.source != .test else { return }
        queueLog(PrebolusTimerLogEntry(
            date: current.startDate,
            note: PrebolusTimerRules.logNote(for: current, outcome: outcome)
        ))
    }

    private func clearRun() {
        run = nil
        saveRun()
        sawDeliveryProgress = false
        finishTimer?.invalidate()
        finishTimer = nil
        endLiveActivities()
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
        content.sound = finishSound
        content.userInfo = ["prebolusTimer": true]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(run.endDate.timeIntervalSinceNow, 1), repeats: false)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        center.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: trigger)) { error in
            if let error {
                warning(.service, "Pre-bolus timer: notification not scheduled: \(error.localizedDescription)")
            }
        }
    }

    private var finishSound: UNNotificationSound? {
        let settings = settingsManager.settings
        guard settings.prebolusTimerPlaysSound else { return nil }
        return settings.prebolusTimerSound.isEmpty ? .default : UNNotificationSound(named: .init(settings.prebolusTimerSound))
    }

    private func removeFinishNotification() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
    }

    // MARK: - Live Activity

    private var hasLiveActivity: Bool {
        Activity<PrebolusTimerAttributes>.activities.contains { $0.activityState.isShownOrScheduled }
    }

    private func startLiveActivity(for run: PrebolusTimerRun) {
        startLiveActivity(state: .init(startDate: run.startDate, endDate: run.endDate), durationMinutes: run.durationMinutes)
    }

    /// Only works while Trio is in the foreground, which includes the inactive moment while Face ID confirms a bolus.
    private func startLiveActivity(state: PrebolusTimerAttributes.ContentState, durationMinutes: Int) {
        guard showsLiveActivity,
              ActivityAuthorizationInfo().areActivitiesEnabled,
              UIApplication.shared.applicationState != .background,
              Date() < state.endDate
        else { return }

        let existing = Activity<PrebolusTimerAttributes>.activities
        if existing.contains(where: { $0.content.state == state && $0.activityState.isShownOrScheduled }) { return }
        endLiveActivities()
        let attributes = PrebolusTimerAttributes(durationMinutes: durationMinutes)
        let content = ActivityContent(state: state, staleDate: state.staleDate)
        do {
            if #available(iOS 26.0, *), state.startDate > Date() {
                // appears, with an alert, once delivery ends, even if Trio is suspended by then
                _ = try Activity.request(
                    attributes: attributes,
                    content: content,
                    style: .standard,
                    alertConfiguration: Self.startAlert(durationMinutes: durationMinutes),
                    start: state.startDate
                )
            } else {
                _ = try Activity.request(attributes: attributes, content: content)
            }
        } catch {
            warning(.service, "Pre-bolus timer: Live Activity not started: \(error.localizedDescription)")
        }
    }

    /// Works from the background, unlike starting one.
    private func updateLiveActivity(for run: PrebolusTimerRun) {
        guard showsLiveActivity else {
            endLiveActivities()
            return
        }
        let activities = Activity<PrebolusTimerAttributes>.activities
        guard !activities.isEmpty else {
            startLiveActivity(for: run)
            return
        }
        let state = PrebolusTimerAttributes.ContentState(startDate: run.startDate, endDate: run.endDate)
        let content = ActivityContent(state: state, staleDate: state.staleDate)
        for activity in activities where activity.content.state != state {
            // iOS rejects an update to a scheduled activity that doesn't repeat its start alert
            if #available(iOS 26.0, *), activity.activityState == .pending {
                let alert = Self.startAlert(durationMinutes: activity.attributes.durationMinutes)
                Task { await activity.update(content, alertConfiguration: alert) }
            } else {
                Task { await activity.update(content) }
            }
        }
    }

    private static func startAlert(durationMinutes: Int) -> AlertConfiguration {
        AlertConfiguration(
            title: LocalizedStringResource(
                "Pre-bolus timer started",
                comment: "Alert when the pre-bolus timer's Live Activity appears"
            ),
            body: LocalizedStringResource(
                "Counting down \(durationMinutes) min.",
                comment: "Alert when the pre-bolus timer's Live Activity appears; the placeholder is the timer length"
            ),
            sound: .default
        )
    }

    private func endLiveActivities() {
        for activity in Activity<PrebolusTimerAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: - Settings

    nonisolated func settingsDidChange(_ settings: TrioSettings) {
        Task { @MainActor [self] in
            if settings.prebolusTimerEnabled {
                guard let run else { return }
                // the running timer picks up a new sound or Live Activity choice
                scheduleFinishNotification(for: run)
                updateLiveActivity(for: run)
                return
            }
            pending = nil
            if let current = run, !current.deliveryConfirmed {
                withdraw()
            } else {
                cancel(reason: .turnedOff)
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

    /// Notes not yet uploaded, kept across launches until Nightscout accepts them.
    private var unsentLog: [PrebolusTimerLogEntry] {
        get {
            guard let data = defaults.data(forKey: Self.unsentLogKey) else { return [] }
            return (try? JSONDecoder().decode([PrebolusTimerLogEntry].self, from: data)) ?? []
        }
        set {
            let kept = Array(newValue.suffix(Self.unsentLogLimit))
            if kept.isEmpty {
                defaults.removeObject(forKey: Self.unsentLogKey)
            } else if let data = try? JSONEncoder().encode(kept) {
                defaults.set(data, forKey: Self.unsentLogKey)
            }
        }
    }

    private func queueLog(_ entry: PrebolusTimerLogEntry) {
        debug(.service, "Pre-bolus timer: \(entry.note)")
        unsentLog.append(entry)
        flushLog()
    }

    private func flushLog() {
        guard !isFlushingLog, !unsentLog.isEmpty else { return }
        isFlushingLog = true
        Task { [self] in
            defer { isFlushingLog = false }
            for entry in unsentLog {
                guard await nightscoutManager.uploadNoteTreatment(note: entry.note, date: entry.date) else { return }
                unsentLog.removeAll { $0 == entry }
            }
        }
    }
}

private extension ActivityState {
    var isShownOrScheduled: Bool {
        if #available(iOS 26.0, *), self == .pending { return true }
        return self == .active || self == .stale
    }
}
