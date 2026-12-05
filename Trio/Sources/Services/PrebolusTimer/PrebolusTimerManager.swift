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
/// - The timer starts when the bolus finishes. A cancelled or failed bolus starts nothing.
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

    private enum Pending {
        /// Armed just before `enactBolus`; waits for the pump to accept it.
        case armed(PrebolusMealBolus, at: Date)
        /// The pump accepted it; waits for delivery to finish.
        case delivering(PrebolusMealBolus, since: Date, sawProgress: Bool)
    }

    private var pending: Pending?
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
        pending = .armed(PrebolusMealBolus(bolusUnits: bolusUnits, carbs: carbs, source: source), at: Date())
        debug(.service, "Pre-bolus timer: armed for \(bolusUnits) U with \(carbs) g via \(source.rawValue)")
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
                guard let self, self.pending != nil else { return }
                debug(.service, "Pre-bolus timer: bolus \(note.name == .trioManualBolusFailed ? "failed" : "cancelled"), no timer")
                self.pending = nil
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
                if let run = self.run { self.startLiveActivity(for: run) }
            }
            .store(in: &lifetime)
    }

    private func manualBolusEnacted() {
        guard case let .armed(meal, armedAt) = pending else { return }
        guard Date().timeIntervalSince(armedAt) <= Self.armedLifetime else {
            pending = nil
            return
        }
        pending = .delivering(meal, since: Date(), sawProgress: false)
    }

    private func bolusProgressChanged(_ progress: Decimal?) {
        guard case let .delivering(meal, since, sawProgress) = pending else { return }

        if let progress {
            if progress >= Self.completeFraction {
                pending = nil
                start(meal)
            } else if !sawProgress {
                pending = .delivering(meal, since: since, sawProgress: true)
            }
            return
        }

        // The reporter went away before delivery completed: interrupted, so no timer.
        if sawProgress {
            debug(.service, "Pre-bolus timer: bolus ended before completing, no timer")
            pending = nil
        }
    }

    // MARK: - Running

    private func start(_ meal: PrebolusMealBolus) {
        guard isEnabled, run == nil else { return }
        let newRun = PrebolusTimerRun(
            id: UUID(),
            startDate: Date(),
            durationMinutes: configuredMinutes,
            bolusUnits: meal.bolusUnits,
            carbs: meal.carbs,
            source: meal.source
        )
        run = newRun
        saveRun()
        scheduleFinishNotification(for: newRun)
        scheduleFinishTimer(for: newRun)
        startLiveActivity(for: newRun)
        debug(.service, "Pre-bolus timer: started \(newRun.durationMinutes) min")
    }

    /// The X on the Home tab, or the setting being switched off.
    func cancel(reason: PrebolusTimerCancelReason = .user) {
        guard let current = run else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        end(current, outcome: .cancelled(at: Date(), reason: reason))
    }

    /// Finishes the timer if it is due. Safe to call at any time.
    func refresh() {
        if case let .armed(_, armedAt) = pending, Date().timeIntervalSince(armedAt) > Self.armedLifetime {
            pending = nil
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
        center.add(request) { error in
            if let error {
                warning(.service, "Pre-bolus timer: notification not scheduled: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Live Activity

    private func startLiveActivity(for run: PrebolusTimerRun) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled, Date() < run.endDate else { return }
        guard UIApplication.shared.applicationState == .active else {
            debug(.service, "Pre-bolus timer: in the background, Live Activity waits for Trio to open")
            return
        }
        let state = PrebolusTimerAttributes.ContentState(startDate: run.startDate, endDate: run.endDate)
        let existing = Activity<PrebolusTimerAttributes>.activities
        if existing.contains(where: { $0.content.state == state && $0.activityState == .active }) { return }
        for activity in existing {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        do {
            _ = try Activity.request(
                attributes: PrebolusTimerAttributes(durationMinutes: run.durationMinutes),
                content: ActivityContent(state: state, staleDate: run.endDate),
                pushType: nil
            )
        } catch {
            warning(.service, "Pre-bolus timer: Live Activity not started: \(error.localizedDescription)")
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
            guard !settings.prebolusTimerEnabled else { return }
            self.pending = nil
            self.cancel(reason: .turnedOff)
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
