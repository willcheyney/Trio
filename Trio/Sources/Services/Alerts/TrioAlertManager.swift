import Combine
import Foundation
import LoopKit
import Swinject
import UIKit
import UserNotifications

protocol TrioAlertManager: AnyObject {
    func issueAlert(_ alert: Alert)
    /// CGM-style glucose alarm: one short chime instead of a looping sound,
    /// never routed through AlarmKit (which rings until Stop). Bypasses the
    /// 5-min throttle so the coordinator's repeat cadence is authoritative —
    /// the coordinator is responsible for not calling this more often.
    func issueChimeAlert(_ alert: Alert)
    /// False once the alert has been acknowledged, snoozed or retracted.
    func isAlertActive(identifier: Alert.Identifier) -> Bool
    func retractAlert(identifier: Alert.Identifier)
    /// Re-presents unacknowledged history alerts after a cold start — the
    /// in-app presentation state dies with the process, but the history
    /// entry and the OS-side notifications survive.
    func replayUnacknowledgedAlerts()

    func register(responder: AlertResponder, for managerIdentifier: String)
    func register(soundVendor: AlertSoundVendor, for managerIdentifier: String)
    func unregister(managerIdentifier: String)

    func handleAcknowledgement(identifier: Alert.Identifier)
    func handleNotificationResponse(_ response: UNNotificationResponse)
    func acknowledgeAllOutstanding()
    /// Canonical snooze entry point used by every snooze surface:
    /// Snooze module, phone UN action, watch UN action, in-app banner.
    /// Persists snoozeUntilDate, mutes AlertMuter, clears any pending
    /// non-critical UNs, silences anything already ringing, broadcasts
    /// `SnoozeObserver`. A snooze silences every alarm, critical included.
    @MainActor func applySnooze(for duration: TimeInterval) async
    /// Removes pending + already-delivered non-critical user notifications
    /// posted via the new alert pipeline. Used internally when a snooze
    /// begins so previously-scheduled delayed alerts (e.g. not-looping)
    /// don't fire during the snooze window. Critical UNs are left in
    /// place so they stay visible; they are posted without sound while muted.
    func clearPendingNonCriticalNotifications()

    var muter: AlertMuter { get }
    var modalScheduler: TrioModalAlertScheduler { get }

    func soundURL(for alert: Alert) -> URL?
}

final class BaseTrioAlertManager: TrioAlertManager, Injectable {
    private struct WeakRef {
        weak var ref: AnyObject?
    }

    static let managerIdentifier = "Trio"
    static let soundsDirectoryName = "Sounds"

    @Injected() private var alertHistoryStorage: AlertHistoryStorage!
    @Injected() private var broadcaster: Broadcaster!

    let muter: AlertMuter
    private let throttler: AlertThrottler
    private let soundLoader: AlertSoundLoader
    /// Created lazily on first main-actor access. `CriticalAlertAudioPlayer`
    /// is `@MainActor` (its `MPVolumeView` + `Timer` members require main),
    /// but `BaseTrioAlertManager.init` runs on the Swinject resolve thread.
    @MainActor private var criticalAudioPlayer: CriticalAlertAudioPlayer?
    /// The alert whose sound `criticalAudioPlayer` is currently playing.
    /// Retracting or acknowledging a *different* alert must not silence it —
    /// e.g. on a Low → Urgent Low transition the coordinator issues Urgent
    /// Low and then retracts Low in the same pass.
    @MainActor private var criticalAudioOwner: Alert.Identifier?
    /// Preferred audible channel on iOS 26+. Falls back to `criticalAudioPlayer`
    /// when AlarmKit is unavailable or the user hasn't authorized it.
    @MainActor private var alarmScheduler: CriticalAlertAlarmScheduler?
    /// Mirror of `CriticalAlertAlarmScheduler.isAuthorizedAndAvailable`, read
    /// off the main actor so `issueAlert` can decide synchronously whether
    /// AlarmKit will sound this alert.
    private var alarmKitAvailable = false

    let modalScheduler: TrioModalAlertScheduler
    private let userNotificationScheduler: TrioUserNotificationAlertScheduler

    private let queue = DispatchQueue(label: "BaseTrioAlertManager.queue")
    private var responders: [String: WeakRef] = [:]
    private var soundVendors: [String: WeakRef] = [:]
    private var liveAlerts: [Alert.Identifier: Alert] = [:]

    init(resolver: Resolver) {
        muter = AlertMuter()
        throttler = AlertThrottler()
        let soundsRoot = FileManager.default
            .urls(for: .libraryDirectory, in: .userDomainMask)
            .last!
            .appendingPathComponent(Self.soundsDirectoryName, isDirectory: true)
        soundLoader = AlertSoundLoader(destination: soundsRoot)
        modalScheduler = TrioModalAlertScheduler()
        userNotificationScheduler = TrioUserNotificationAlertScheduler(
            notificationCenter: UNUserNotificationCenter.current()
        )
        injectServices(resolver)
        modalScheduler.responder = self
        userNotificationScheduler.responder = self
        // Rehydrate the in-memory mute window from the persisted snoozeUntilDate
        // so a force-quit + relaunch during an active snooze still suppresses
        // non-critical alerts until the originally-chosen end time.
        let defaults = UserDefaults.standard
        if let until = defaults.object(forKey: Self.snoozeUntilDateKey) as? Date, until > Date() {
            // from its original start, so the watch's snooze ring carries on where it was
            let start = defaults.object(forKey: Self.snoozeStartDateKey) as? Date ?? Date()
            muter.mute(for: until.timeIntervalSince(start), from: start)
        }

        // Seed AlarmKit availability now; `didBecomeActive` refreshes it later.
        // Without this an alarm firing before the first foreground would get
        // both the notification sound and the AlarmKit alarm.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if alarmScheduler == nil { alarmScheduler = CriticalAlertAlarmScheduler() }
            alarmKitAvailable = alarmScheduler?.isAuthorizedAndAvailable ?? false
        }

        // AlarmKit's Stop button runs an AppIntent in a fresh process slice
        // with no reference to this manager, so it routes through the shared
        // bridge. Register here; taps queued before this point are flushed.
        Task { @MainActor [weak self] in
            CriticalAlertAcknowledgementBridge.shared.setHandler { identifier in
                self?.handleAcknowledgement(identifier: identifier)
            }
        }

        // iOS doesn't fire `didReceive` on swipe for critical UNs, so we
        // can't rely on the callback for alerts that override Silence & DnD.
        // On foreground, mirror iOS: any banner whose UN is no longer in the
        // delivered list gets hidden.
        Foundation.NotificationCenter.default.addObserver(
            self,
            selector: #selector(reconcileBannersWithDeliveredNotifications),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func reconcileBannersWithDeliveredNotifications() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if alarmScheduler == nil { alarmScheduler = CriticalAlertAlarmScheduler() }
            alarmKitAvailable = alarmScheduler?.isAuthorizedAndAvailable ?? false
        }

        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            // Without authorization nothing is ever "delivered", so a missing
            // notification carries no dismissal signal — bail entirely.
            guard settings.authorizationStatus == .authorized else { return }
            center.getDeliveredNotifications { delivered in
                center.getPendingNotificationRequests { pending in
                    guard let self else { return }
                    // Delivered ∪ pending — a replayed .delayed banner may fire
                    // moments before its OS notification moves pending→delivered.
                    let knownIDs = Set(
                        (delivered.map(\.request) + pending).compactMap { request -> Alert.Identifier? in
                            let userInfo = request.content.userInfo
                            guard
                                let managerId = userInfo[AlertUserInfoKey.managerIdentifier.rawValue] as? String,
                                let alertId = userInfo[AlertUserInfoKey.alertIdentifier.rawValue] as? String
                            else { return nil }
                            return Alert.Identifier(managerIdentifier: managerId, alertIdentifier: alertId)
                        }
                    )
                    DispatchQueue.main.async {
                        let stale = self.modalScheduler.active
                            .map(\.identifier)
                            .filter { !knownIDs.contains($0) }
                        for identifier in stale {
                            // The notification is gone from Notification Center —
                            // same gesture as swiping it away, so treat it as a
                            // dismissal: ack (history + device) + 15-min snooze.
                            self.requestSnooze(identifier: identifier, duration: 15 * 60)
                            self.modalScheduler.unschedule(identifier: identifier)
                        }
                    }
                }
            }
        }
    }

    /// Falls back to in-process AVAudioPlayer for `.critical` alerts on
    /// builds without the Critical Alerts entitlement. iOS silently
    /// downgrades `.criticalSoundNamed` and `.defaultCritical` to a regular
    /// notification without the entitlement, which DnD / silent switch /
    /// Focus modes then mute — dangerous for an overnight urgent-low.
    /// `.playback` audio session bypasses those.
    ///
    /// Only fires for immediate-trigger alerts; delayed/repeating go
    /// through UNNotification at fire time. No-op when muted or non-critical.
    private func playCriticalAudioFallbackIfNeeded(_ alert: Alert, muted: Bool) {
        guard alert.interruptionLevel == .critical, !muted else { return }
        // Honor `playsSound: false` (alert was issued with sound: nil) —
        // user explicitly opted out of audio on this alarm.
        guard let soundName = alert.sound?.filename else { return }
        Task { @MainActor in
            // AlarmKit pierces silent/Focus and survives app suspension.
            if alarmScheduler == nil { alarmScheduler = CriticalAlertAlarmScheduler() }
            let scheduled = alarmScheduler?.scheduleAlarm(for: alert) { [weak self] in
                Task { @MainActor in self?.playAudioFallback(soundNamed: soundName, for: alert.identifier) }
            } ?? false
            guard !scheduled else { return }
            // Fallback: in-process audio. Only sounds while Trio is running.
            playAudioFallback(soundNamed: soundName, for: alert.identifier)
        }
    }

    @MainActor private func playAudioFallback(soundNamed soundName: String, for identifier: Alert.Identifier) {
        if criticalAudioPlayer == nil { criticalAudioPlayer = CriticalAlertAudioPlayer() }
        criticalAudioOwner = identifier
        criticalAudioPlayer?.play(soundNamed: soundName)
    }

    /// Stops whatever critical alarm is sounding right now (AlarmKit or
    /// in-app audio) without acknowledging it, so a snooze is silent at once.
    @MainActor private func silenceRingingAlarms() {
        criticalAudioOwner = nil
        criticalAudioPlayer?.stop()
        alarmScheduler?.cancelAllAlarms()
    }

    /// Stops in-process audio only if it belongs to `identifier`.
    @MainActor private func stopCriticalAudio(for identifier: Alert.Identifier) {
        guard criticalAudioOwner == identifier else { return }
        criticalAudioOwner = nil
        criticalAudioPlayer?.stop()
    }

    // MARK: - Issue / Retract

    func issueAlert(_ alert: Alert) {
        issue(alert, chime: false)
    }

    func issueChimeAlert(_ alert: Alert) {
        // Each chime is a deliberate reminder from the coordinator's own
        // cadence; the 5-min throttle would drop a 5-min reminder that lands
        // a few seconds early.
        throttler.reset(identifier: alert.identifier)
        issue(alert, chime: true)
    }

    private func issue(_ alert: Alert, chime: Bool) {
        debug(
            .service,
            "TrioAlertManager.issueAlert \(alert.identifier.value) level=\(alert.interruptionLevel) chime=\(chime)"
        )

        let now = Date()
        let fireDate: Date
        switch alert.trigger {
        case .immediate: fireDate = now
        case let .delayed(interval),
             let .repeating(interval): fireDate = now.addingTimeInterval(interval)
        }

        // Catalog-known alerts (pump, CGM lifecycle, Trio algorithm) get the
        // user's Device Alarms tier config applied — tone, Play Sound,
        // Override Silence & Focus, day/night window. Everything else
        // (Trio-internal glucose, owned by `GlucoseAlertCoordinator`) is
        // passed through with the level and sound its producer chose.
        let effective: Alert
        if let entry = AlertCatalogRegistry.lookup(alert.identifier) {
            // Tier comes from the catalog, never from the post-override
            // level: a Time-Sensitive alarm with "Override Silence & Focus"
            // on still snoozes and configures as Time-Sensitive.
            guard let tier = DeviceAlertSeverity(level: entry.interruptionLevel) else { return }

            // Per-tier snooze. Critical tier ignores snooze.
            if tier != .critical, DeviceAlertsStore.shared.isTierSnoozed(tier, at: fireDate) {
                debug(.service, "TrioAlertManager dropped \(alert.identifier.value): tier \(tier) snoozed")
                return
            }
            // nil = every variant in the tier disabled, user opted out.
            let isNight = GlucoseAlertsStore.shared.configuration.isNight(at: now)
            guard let config = DeviceAlertsStore.shared.config(for: tier, at: now, isNight: isNight) else {
                debug(
                    .service,
                    "TrioAlertManager dropped \(alert.identifier.value): all variants in tier \(tier) disabled"
                )
                return
            }
            effective = Self.applyDeviceSeverityConfig(config, entry: entry, to: alert)
        } else {
            effective = alert
        }

        // Non-critical alerts are suppressed entirely while muted. Critical
        // alerts are still shown during a snooze but make no sound (no UN
        // sound, no AlarmKit, no audio fallback) — a snooze silences every
        // alarm until it expires.
        if effective.interruptionLevel != .critical, muter.shouldMute(at: fireDate) {
            debug(.service, "TrioAlertManager muted \(effective.identifier.value) (snooze window active)")
            return
        }
        guard throttler.shouldDeliver(effective) else {
            debug(.service, "TrioAlertManager throttled \(effective.identifier.value)")
            return
        }
        queue.async {
            self.liveAlerts[effective.identifier] = effective
        }
        recordIssued(effective)
        let muted = muter.shouldMute(at: fireDate)
        modalScheduler.schedule(effective)
        if chime {
            deliverChime(effective, muted: muted)
            return
        }
        // AlarmKit sounds critical alerts itself; posting the notification with
        // a sound too would play the tone twice, at once.
        let alarmKitWillSound = alarmKitAvailable
            && effective.interruptionLevel == .critical
            && effective.sound?.filename != nil
            && !muted
        userNotificationScheduler.schedule(
            effective,
            muted: muted,
            soundURL: soundLoader.url(for: effective),
            silenced: alarmKitWillSound
        )
        // `.delayed`/`.repeating` alerts start their audio when the timer
        // fires (`alertDidFire`), not now — this is only their arm time.
        if case .immediate = effective.trigger {
            playCriticalAudioFallbackIfNeeded(effective, muted: muted)
        }
    }

    /// How long a CGM-style chime rings before Trio stops it.
    private static let chimeDuration: TimeInterval = 3

    /// Posts a CGM-style alarm's notification and plays its single chime,
    /// choosing a channel that can actually be heard:
    /// - Override off (or muted): the notification's own sound, which plays
    ///   once and obeys Silent Mode / Focus.
    /// - Trio on screen: in-app one-shot audio (bypasses Silent Mode).
    /// - Trio in the background / phone locked: an AlarmKit alarm stopped
    ///   after `chimeDuration`. In-app audio started from the background is
    ///   not reliably audible, so it isn't relied on there.
    /// - Neither available: in-app audio attempt plus the notification's own
    ///   sound, so the alert is never posted silently.
    private func deliverChime(_ alert: Alert, muted: Bool) {
        let soundURL = soundLoader.url(for: alert)
        guard alert.interruptionLevel == .critical, !muted, let soundName = alert.sound?.filename else {
            debug(.service, "TrioAlertManager chime \(alert.identifier.value): notification sound only")
            userNotificationScheduler.schedule(alert, muted: muted, soundURL: soundURL)
            return
        }
        Task { @MainActor in
            if alarmScheduler == nil { alarmScheduler = CriticalAlertAlarmScheduler() }
            // A previous chime or continuous alarm may still be ringing via
            // AlarmKit under this identifier.
            alarmScheduler?.cancelAlarm(for: alert.identifier)
            stopCriticalAudio(for: alert.identifier)

            let isForeground = UIApplication.shared.applicationState == .active
            if isForeground, playChimeInProcess(soundName, for: alert.identifier) {
                debug(.service, "TrioAlertManager chime \(alert.identifier.value): in-app audio (foreground)")
                userNotificationScheduler.schedule(alert, muted: muted, soundURL: soundURL, silenced: true)
                return
            }
            let alarmKitScheduled = alarmScheduler?.scheduleAlarm(
                for: alert,
                stopAfter: Self.chimeDuration
            ) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    debug(.service, "TrioAlertManager chime \(alert.identifier.value): AlarmKit failed, falling back")
                    self.playChimeInProcess(soundName, for: alert.identifier)
                    self.userNotificationScheduler.schedule(alert, muted: muted, soundURL: soundURL)
                }
            } ?? false
            if alarmKitScheduled {
                debug(.service, "TrioAlertManager chime \(alert.identifier.value): AlarmKit (foreground=\(isForeground))")
                userNotificationScheduler.schedule(alert, muted: muted, soundURL: soundURL, silenced: true)
                return
            }
            let played = playChimeInProcess(soundName, for: alert.identifier)
            debug(
                .service,
                "TrioAlertManager chime \(alert.identifier.value): AlarmKit unavailable, in-app audio started=\(played), notification sound on"
            )
            userNotificationScheduler.schedule(alert, muted: muted, soundURL: soundURL)
        }
    }

    @MainActor @discardableResult private func playChimeInProcess(
        _ soundName: String,
        for identifier: Alert.Identifier
    ) -> Bool {
        if criticalAudioPlayer == nil { criticalAudioPlayer = CriticalAlertAudioPlayer() }
        criticalAudioOwner = identifier
        return criticalAudioPlayer?.playOnce(soundNamed: soundName, maxDuration: Self.chimeDuration) ?? false
    }

    /// Overlays the user's Device Alarms tier config onto a catalog-known
    /// alert. Plugins issue their alerts without a sound, so this is what
    /// gives a pump/CGM alarm the tone the user picked — and what engages
    /// `CriticalAlertAudioPlayer`, which needs a filename to play.
    /// Static so tests can exercise it without the Swinject graph.
    static func applyDeviceSeverityConfig(
        _ config: DeviceAlertSeverityConfig,
        entry: Alert.CatalogEntry,
        to alert: Alert
    ) -> Alert {
        Alert(
            identifier: alert.identifier,
            foregroundContent: alert.foregroundContent,
            backgroundContent: alert.backgroundContent,
            trigger: alert.trigger,
            // Escalate only — the catalog level is the floor, so the override
            // toggle can't demote a Critical alarm or promote a Normal one
            // past what the catalog says it is.
            interruptionLevel: config.overridesSilenceAndDND ? .critical : entry.interruptionLevel,
            sound: config.playsSound ? .sound(name: config.soundFilename) : nil,
            metadata: alert.metadata
        )
    }

    func retractAlert(identifier: Alert.Identifier) {
        queue.async {
            self.liveAlerts.removeValue(forKey: identifier)
        }
        modalScheduler.unschedule(identifier: identifier)
        userNotificationScheduler.unschedule(identifier: identifier)
        throttler.reset(identifier: identifier)
        Task { @MainActor in
            stopCriticalAudio(for: identifier)
            alarmScheduler?.cancelAlarm(for: identifier)
        }
        alertHistoryStorage.removeAlert(identifier: identifier.alertIdentifier)
    }

    /// Cold-start replay. Deliberately skips `recordIssued` (entry already
    /// exists), the UN scheduler (pending/delivered notifications survive
    /// termination at OS level), the throttler (a genuine producer re-issue
    /// must still deliver fully), and critical audio.
    func replayUnacknowledgedAlerts() {
        let now = Date()
        let entries = AlertColdStartReplay.newestPerIdentifier(
            alertHistoryStorage.unacknowledgedAlertsWithinLast24Hours()
        )
        let muted = muter.shouldMute(at: now)
        for entry in entries {
            switch AlertColdStartReplay.decision(
                for: entry,
                now: now,
                isTierSnoozed: { DeviceAlertsStore.shared.isTierSnoozed($0, at: now) },
                isMuted: muted
            ) {
            case let .replay(alert):
                debug(.service, "TrioAlertManager replaying \(alert.identifier.value)")
                queue.async { self.liveAlerts[alert.identifier] = alert }
                modalScheduler.schedule(alert)
            case .acknowledgeSilently:
                alertHistoryStorage.acknowledgeAlert(entry.issuedDate, nil)
            case .skip:
                break
            }
        }
    }

    // MARK: - Acknowledgement

    func handleAcknowledgement(identifier: Alert.Identifier) {
        modalScheduler.unschedule(identifier: identifier)
        userNotificationScheduler.unschedule(identifier: identifier)
        Task { @MainActor in
            stopCriticalAudio(for: identifier)
            alarmScheduler?.cancelAlarm(for: identifier)
        }
        // All matching entries — replay + a genuine re-issue can coexist.
        alertHistoryStorage.acknowledgeAllEntries(
            managerIdentifier: identifier.managerIdentifier,
            alertIdentifier: identifier.alertIdentifier
        )
        queue.async {
            self.liveAlerts.removeValue(forKey: identifier)
        }
        acknowledgeOnDevice(identifier: identifier)
    }

    /// Forwards the user's response to the issuing device manager — pump alerts
    /// need this to also clear the alert on the device itself (e.g. pod beeps).
    /// Only device managers register as responders (currently just the pump
    /// manager), so Trio-internal alerts (glucose, not-looping, algorithm)
    /// never match and bail out here.
    private func acknowledgeOnDevice(identifier: Alert.Identifier) {
        guard let responder = queue.sync(execute: { responders[identifier.managerIdentifier]?.ref as? AlertResponder })
        else { return }
        responder.acknowledgeAlert(alertIdentifier: identifier.alertIdentifier) { error in
            if let error = error {
                debug(.service, "AlertManager ack failed for \(identifier.value): \(error)")
            }
        }
    }

    func handleNotificationResponse(_ response: UNNotificationResponse) {
        let userInfo = response.notification.request.content.userInfo
        guard
            let managerId = userInfo[AlertUserInfoKey.managerIdentifier.rawValue] as? String,
            let alertId = userInfo[AlertUserInfoKey.alertIdentifier.rawValue] as? String
        else { return }
        let identifier = Alert.Identifier(managerIdentifier: managerId, alertIdentifier: alertId)

        // Swipe = 15-min snooze (mirrors the in-app banner's swipe-up).
        // Tap and action buttons keep the full-ack path.
        if response.actionIdentifier == UNNotificationDismissActionIdentifier {
            modalScheduler.snooze(identifier: identifier, duration: 15 * 60)
            userNotificationScheduler.unschedule(identifier: identifier)
            return
        }

        handleAcknowledgement(identifier: identifier)
    }

    func acknowledgeAllOutstanding() {
        let outstanding = alertHistoryStorage.unacknowledgedAlertsWithinLast24Hours()
        for entry in outstanding {
            let identifier = Alert.Identifier(
                managerIdentifier: entry.managerIdentifier,
                alertIdentifier: entry.alertIdentifier
            )
            handleAcknowledgement(identifier: identifier)
        }
    }

    private func clearPendingNonCriticalNotificationsAndWait() async {
        await withCheckedContinuation { continuation in
            let center = UNUserNotificationCenter.current()
            center.getPendingNotificationRequests { requests in
                let ids = requests
                    .filter { $0.content.interruptionLevel != .critical }
                    .map(\.identifier)
                if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
                center.getDeliveredNotifications { delivered in
                    let ids = delivered
                        .filter { $0.request.content.interruptionLevel != .critical }
                        .map(\.request.identifier)
                    if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
                    continuation.resume()
                }
            }
        }
    }

    func clearPendingNonCriticalNotifications() {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { requests in
            let ids = requests
                .filter { $0.content.interruptionLevel != .critical }
                .map(\.identifier)
            guard !ids.isEmpty else { return }
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
        center.getDeliveredNotifications { delivered in
            let ids = delivered
                .filter { $0.request.content.interruptionLevel != .critical }
                .map(\.request.identifier)
            guard !ids.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Read back at launch, so a relaunch during a snooze keeps it; the Home bell and the
    /// snooze sheet read the end too. The end's key keeps its old name for existing installs.
    private static let snoozeUntilDateKey = "UserNotificationsManager.snoozeUntilDate"
    private static let snoozeStartDateKey = "TrioAlertManager.snoozeStartDate"
    private static let legacyGlucoseNotificationID = "Trio.glucoseNotification"

    @MainActor func applySnooze(for duration: TimeInterval) async {
        let now = Date()
        let untilDate = duration > 0 ? now.addingTimeInterval(duration) : .distantPast
        UserDefaults.standard.set(untilDate, forKey: Self.snoozeUntilDateKey)
        UserDefaults.standard.set(now, forKey: Self.snoozeStartDateKey)

        // Legacy glucose-notification UN cleanup (the new pipeline uses
        // per-alarm identifiers; this catches anything still lingering
        // from older installs).
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.legacyGlucoseNotificationID])
        center.removePendingNotificationRequests(withIdentifiers: [Self.legacyGlucoseNotificationID])

        if duration > 0 {
            muter.mute(for: duration, from: now)
            silenceRingingAlarms()
            await clearPendingNonCriticalNotificationsAndWait()
            modalScheduler.clearNonCriticalBanners()
        } else {
            muter.unmute()
        }

        broadcaster.notify(SnoozeObserver.self, on: .main) { (observer: SnoozeObserver) in
            observer.snoozeDidChange(untilDate)
        }
    }

    // MARK: - Registry

    func register(responder: AlertResponder, for managerIdentifier: String) {
        queue.async {
            self.responders[managerIdentifier] = WeakRef(ref: responder as AnyObject)
        }
    }

    func register(soundVendor: AlertSoundVendor, for managerIdentifier: String) {
        queue.async {
            self.soundVendors[managerIdentifier] = WeakRef(ref: soundVendor as AnyObject)
        }
        soundLoader.copySounds(from: soundVendor, managerIdentifier: managerIdentifier)
    }

    func unregister(managerIdentifier: String) {
        queue.async {
            self.responders.removeValue(forKey: managerIdentifier)
            self.soundVendors.removeValue(forKey: managerIdentifier)
        }
    }

    func soundURL(for alert: Alert) -> URL? {
        soundLoader.url(for: alert)
    }

    // MARK: - Persistence bridge

    private func recordIssued(_ alert: Alert) {
        let entry = AlertEntry(
            alertIdentifier: alert.identifier.alertIdentifier,
            primitiveInterruptionLevel: alert.interruptionLevel.storedValue as? Decimal,
            issuedDate: Date(),
            managerIdentifier: alert.identifier.managerIdentifier,
            triggerType: alert.trigger.storedType,
            triggerInterval: alert.trigger.storedInterval as? Decimal,
            contentTitle: alert.foregroundContent?.title ?? alert.backgroundContent.title,
            contentBody: alert.foregroundContent?.body ?? alert.backgroundContent.body
        )
        alertHistoryStorage.addAlert(entry)
    }
}

extension BaseTrioAlertManager: TrioModalAlertResponder, TrioUserNotificationAlertResponder {
    func requestSnooze(identifier: Alert.Identifier, duration: TimeInterval) {
        // Dismissal is the user's response — full ack (history + device) first.
        handleAcknowledgement(identifier: identifier)
        let untilDate = duration > 0 ? Date().addingTimeInterval(duration) : .distantPast
        if let glucoseType = GlucoseAlertType(slug: identifier.alertIdentifier) {
            broadcaster.notify(GlucoseSnoozeObserver.self, on: .main) { (observer: GlucoseSnoozeObserver) in
                observer.snoozeGlucoseType(glucoseType, until: untilDate)
            }
        } else if let entry = AlertCatalogRegistry.lookup(identifier),
                  let tier = DeviceAlertSeverity(level: entry.interruptionLevel),
                  tier != .critical
        {
            guard !entry.concept.isEscalationStep else { return }
            DeviceAlertsStore.shared.snoozeTier(tier, until: untilDate)
            dismissAlertsInTier(tier, excluding: identifier)
        } else {
            Task { @MainActor [weak self] in
                await self?.applySnooze(for: duration)
            }
        }
    }

    /// Same-tier siblings visible when the user snoozes one alert get the
    /// same treatment — acknowledged (history + device), not silently
    /// retracted with their history entries deleted.
    private func dismissAlertsInTier(_ tier: DeviceAlertSeverity, excluding: Alert.Identifier) {
        let toDismiss: [Alert.Identifier] = queue.sync {
            liveAlerts.compactMap { id, _ in
                guard id != excluding,
                      let entry = AlertCatalogRegistry.lookup(id),
                      !entry.concept.isEscalationStep,
                      DeviceAlertSeverity(level: entry.interruptionLevel) == tier
                else { return nil }
                return id
            }
        }
        for id in toDismiss {
            handleAcknowledgement(identifier: id)
        }
    }

    /// Convenience for the UN-action / Watch / Snooze-module paths that
    /// don't have an originating alert identifier — they all want global.
    func requestSnooze(duration: TimeInterval) {
        Task { @MainActor [weak self] in
            await self?.applySnooze(for: duration)
        }
    }

    func alertDidFire(_ alert: Alert) {
        playCriticalAudioFallbackIfNeeded(alert, muted: muter.shouldMute(at: Date()))
    }

    func isAlertActive(identifier: Alert.Identifier) -> Bool {
        queue.sync { liveAlerts[identifier] != nil }
    }

    func isSnoozeActive(at date: Date) -> Bool {
        muter.shouldMute(at: date)
    }
}

/// Observer for per-type glucose snoozes triggered from an in-app banner.
/// `GlucoseAlertCoordinator` registers and applies the snooze to its
/// `snoozedUntil` field on every matching `GlucoseAlert`.
protocol GlucoseSnoozeObserver {
    func snoozeGlucoseType(_ type: GlucoseAlertType, until: Date)
}

enum AlertUserInfoKey: String {
    case managerIdentifier = "trio.alert.managerIdentifier"
    case alertIdentifier = "trio.alert.alertIdentifier"
}

// MARK: - Muter

final class AlertMuter: ObservableObject {
    @Published private(set) var startDate: Date?
    @Published private(set) var duration: TimeInterval = 0

    func mute(for duration: TimeInterval, from start: Date = Date()) {
        startDate = start
        self.duration = duration
    }

    func unmute() {
        startDate = nil
        duration = 0
    }

    func shouldMute(at date: Date) -> Bool {
        guard let start = startDate else { return false }
        return date >= start && date < start.addingTimeInterval(duration)
    }

    var endsAt: Date? {
        guard let start = startDate else { return nil }
        return start.addingTimeInterval(duration)
    }
}

// MARK: - Throttler

final class AlertThrottler {
    private let queue = DispatchQueue(label: "AlertThrottler.queue")
    private var lastDelivered: [Alert.Identifier: Date] = [:]
    private let minimumInterval: TimeInterval = 5 * 60

    func shouldDeliver(_ alert: Alert) -> Bool {
        queue.sync {
            let now = Date()
            if let last = lastDelivered[alert.identifier], now.timeIntervalSince(last) < minimumInterval {
                return false
            }
            lastDelivered[alert.identifier] = now
            return true
        }
    }

    func reset(identifier: Alert.Identifier) {
        queue.sync { _ = lastDelivered.removeValue(forKey: identifier) }
    }
}

// MARK: - Sound loader

final class AlertSoundLoader {
    private let destination: URL
    private let fileManager: FileManager

    init(destination: URL, fileManager: FileManager = .default) {
        self.destination = destination
        self.fileManager = fileManager
        try? fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
    }

    func copySounds(from vendor: AlertSoundVendor, managerIdentifier: String) {
        guard let sourceBase = vendor.getSoundBaseURL() else { return }
        for sound in vendor.getSounds() {
            guard let filename = sound.filename else { continue }
            let source = sourceBase.appendingPathComponent(filename)
            let dest = destination.appendingPathComponent(Self.namespaced(managerIdentifier, filename))
            guard fileManager.fileExists(atPath: source.path) else { continue }
            if fileManager.fileExists(atPath: dest.path) { continue }
            try? fileManager.copyItem(at: source, to: dest)
        }
    }

    func url(for alert: Alert) -> URL? {
        guard let filename = alert.sound?.filename else { return nil }
        let url = destination
            .appendingPathComponent(Self.namespaced(alert.identifier.managerIdentifier, filename))
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// iOS only resolves `UNNotificationSoundName` against the flat top level of
    /// `Library/Sounds`, so vendor sounds are namespaced instead of nested.
    static func namespaced(_ managerIdentifier: String, _ filename: String) -> String {
        "\(managerIdentifier)-\(filename)"
    }
}
