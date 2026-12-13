import SwiftUI

/// A bell button for snoozing every Trio alert, the size and place of the glucose bobble. While a snooze runs, the
/// bell is crossed out inside a ring that empties as the snooze runs, with the time left beneath it, and the options
/// start with ending it.
struct AlertSnoozeWatchView: View {
    let state: WatchState

    @State private var isShowingOptions = false

    var body: some View {
        VStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remainingMinutes = Self.remainingMinutes(until: state.alertsSnoozedUntil, at: context.date)

                Button {
                    isShowingOptions = true
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: remainingMinutes > 0 ? "bell.slash.fill" : "bell.fill")
                            .font(.system(size: state.deviceType.bobbleDiameter * 0.4))
                            .foregroundStyle(remainingMinutes > 0 ? .secondary : .primary)
                            .frame(width: state.deviceType.bobbleDiameter, height: state.deviceType.bobbleDiameter)
                            .overlay(CountdownRing(remainingFraction: snoozeRemainingFraction(at: context.date)))

                        if remainingMinutes > 0 {
                            Text(Self.remainingLabel(minutes: remainingMinutes))
                                .font(.headline).fontDesign(.rounded)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Alarms"))
                .accessibilityValue(Text(remainingMinutes > 0 ? Self.remainingLabel(minutes: remainingMinutes) : ""))
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $isShowingOptions) {
            options
        }
    }

    private var options: some View {
        List {
            if Self.remainingMinutes(until: state.alertsSnoozedUntil, at: Date()) > 0 {
                Button(role: .destructive) {
                    choose(minutes: 0)
                } label: {
                    Label("End Snooze", systemImage: "bell.fill")
                }
            }

            ForEach(NotificationResponseAction.allCases, id: \.self) { action in
                Button(action.localizedTitle) {
                    choose(minutes: action.minutes)
                }
            }
        }
        .navigationTitle("Snooze Alerts")
    }

    /// How much of the snooze is left, for the ring; empty when not snoozed.
    private func snoozeRemainingFraction(at now: Date) -> Double {
        let total = state.alertsSnoozedUntil.timeIntervalSince(state.alertsSnoozedFrom)
        guard total > 0 else { return 0 }
        return min(max(state.alertsSnoozedUntil.timeIntervalSince(now) / total, 0), 1)
    }

        private func choose(minutes: Int) {
        state.sendSnoozeRequest(minutes: minutes)
        isShowingOptions = false
    }

    /// Rounded to the nearest minute, but never 0 while any of the snooze is left.
    private static func remainingMinutes(until date: Date, at now: Date) -> Int {
        let seconds = date.timeIntervalSince(now)
        return seconds > 0 ? max(Int((seconds / 60).rounded()), 1) : 0
    }

    /// The phone's alarm pill reads minutes; past an hour, hours and minutes are easier to take in at a glance.
    private static func remainingLabel(minutes: Int) -> String {
        minutes < 60 ? "\(minutes) m" : "\(minutes / 60) h \(minutes % 60) m"
    }
}
