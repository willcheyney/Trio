import ActivityKit
import SwiftUI
import WidgetKit

#if canImport(AlarmKit)
    import AlarmKit

    /// Renders the meal-time reminder countdown on the Lock Screen and in the Dynamic Island, driven by an
    /// AlarmKit `AlarmAttributes<MealTimeReminderMetadata>` alarm.
    @available(iOS 26.0, *) struct MealTimeReminderWidget: Widget {
        var body: some WidgetConfiguration {
            ActivityConfiguration(for: AlarmAttributes<MealTimeReminderMetadata>.self) { context in
                MealTimeReminderLockScreenView(context: context)
                    .padding()
                    .activityBackgroundTint(Color.black.opacity(0.55))
            } dynamicIsland: { context in
                DynamicIsland {
                    DynamicIslandExpandedRegion(.leading) {
                        Image(systemName: "fork.knife")
                            .foregroundStyle(context.attributes.tintColor)
                            .font(.title2)
                    }
                    DynamicIslandExpandedRegion(.trailing) {
                        MealTimeReminderCountdownText(context: context)
                            .font(.title2.monospacedDigit())
                            .foregroundStyle(context.attributes.tintColor)
                    }
                    DynamicIslandExpandedRegion(.bottom) {
                        Text(context.mealSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } compactLeading: {
                    Image(systemName: "fork.knife")
                        .foregroundStyle(context.attributes.tintColor)
                } compactTrailing: {
                    MealTimeReminderCountdownText(context: context)
                        .monospacedDigit()
                        .foregroundStyle(context.attributes.tintColor)
                } minimal: {
                    Image(systemName: "fork.knife")
                        .foregroundStyle(context.attributes.tintColor)
                }
                .keylineTint(context.attributes.tintColor)
            }
        }
    }

    // MARK: - Lock Screen

    @available(iOS 26.0, *) private struct MealTimeReminderLockScreenView: View {
        let context: ActivityViewContext<AlarmAttributes<MealTimeReminderMetadata>>

        var body: some View {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "fork.knife")
                    .font(.title)
                    .foregroundStyle(context.attributes.tintColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(context.isAlerting ? "Time to eat" : "Meal-Time Reminder")
                        .font(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    if !context.mealSummary.isEmpty {
                        Text(context.mealSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                MealTimeReminderCountdownText(context: context)
                    .font(.title.monospacedDigit())
                    .foregroundStyle(context.attributes.tintColor)
            }
        }
    }

    // MARK: - Countdown

    @available(iOS 26.0, *) private struct MealTimeReminderCountdownText: View {
        let context: ActivityViewContext<AlarmAttributes<MealTimeReminderMetadata>>

        var body: some View {
            switch context.state.mode {
            case let .countdown(countdown):
                let range = MealTimeReminderCountdown.range(
                    start: context.attributes.metadata?.countdownStart,
                    fireDate: countdown.fireDate,
                    now: .now
                )
                // A timer text takes all the width it is offered, which stretched the compact Dynamic Island
                // across the screen. Sized to a clock face of its longest reading instead.
                Text(range.upperBound.timeIntervalSince(range.lowerBound) >= 3600 ? "0:00:00" : "00:00")
                    .hidden()
                    .overlay(alignment: .trailing) {
                        // A timer interval that starts later is drawn once and stays at its full length, so the
                        // countdown never started once delivery ended. This format tells the system when to redraw.
                        Text(.currentDate, format: .timer(countingDownIn: range.lowerBound ..< range.upperBound))
                            .multilineTextAlignment(.trailing)
                    }
            case .paused:
                Text("Paused")
            case .alert:
                Text("Now")
            }
        }
    }

    // MARK: - Helpers

    @available(iOS 26.0, *)
    private extension ActivityViewContext<AlarmAttributes<MealTimeReminderMetadata>> {
        var isAlerting: Bool {
            if case .alert = state.mode { return true }
            return false
        }

        var mealSummary: String {
            guard let metadata = attributes.metadata else { return "" }
            return MealTimeReminderSummary.compact(carbs: metadata.carbs, bolusAmount: metadata.bolusAmount)
        }
    }
#endif
