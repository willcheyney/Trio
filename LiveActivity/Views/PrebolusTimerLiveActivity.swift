import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen, Dynamic Island and Apple Watch Smart Stack countdown for the pre-bolus timer.
///
/// iOS draws the countdown from the end date, so it keeps running while Trio is suspended. Once the timer ends the
/// activity reads "finished" until Trio ends it. Tapping opens Trio on the Home tab.
struct PrebolusTimerLiveActivity: Widget {
    /// The expanded Dynamic Island clips its bottom corners; this keeps the bar's ends clear of them, and the rows
    /// above aligned with it.
    private static let expandedInset: CGFloat = 12

    var body: some WidgetConfiguration {
        let configuration = ActivityConfiguration(for: PrebolusTimerAttributes.self) { context in
            PrebolusTimerActivityView(context: context)
                .addIsWatchOS()
                .widgetURL(PrebolusTimerLink.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text("Pre-bolus", comment: "Dynamic Island label for the pre-bolus timer")
                    } icon: {
                        Image(systemName: "timer")
                    }
                    // Beside the camera there's little width, so the label shrinks to fit rather than being cut off
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(PrebolusTimerStyle.tint)
                    .padding(.leading, Self.expandedInset)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    PrebolusTimerCountdownText(context: context)
                        .font(.title2).fontWeight(.bold).fontDesign(.rounded)
                        .multilineTextAlignment(.trailing)
                        .padding(.trailing, Self.expandedInset)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        PrebolusTimerSubtitle(context: context, startsLine: true)
                        PrebolusTimerBar(context: context)
                    }
                    .padding(.horizontal, Self.expandedInset)
                }
            } compactLeading: {
                Image(systemName: "timer")
                    .foregroundStyle(PrebolusTimerStyle.tint)
            } compactTrailing: {
                PrebolusTimerCountdownText(context: context)
                    .font(.subheadline).fontWeight(.semibold).fontDesign(.rounded)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 52)
            } minimal: {
                if context.isFinished {
                    Image(systemName: "checkmark")
                        .foregroundStyle(PrebolusTimerStyle.tint)
                } else {
                    ProgressView(
                        timerInterval: context.state.startDate ... context.state.endDate,
                        countsDown: true,
                        label: { EmptyView() },
                        currentValueLabel: {
                            Image(systemName: "timer")
                                .font(.caption2)
                        }
                    )
                    .progressViewStyle(.circular)
                    .tint(PrebolusTimerStyle.tint)
                }
            }
            .widgetURL(PrebolusTimerLink.url)
            .keylineTint(PrebolusTimerStyle.tint)
        }

        // Shown in the Apple Watch Smart Stack, as the glucose Live Activity is.
        if #available(iOS 18.0, *) {
            return configuration.supplementalActivityFamilies([.small])
        } else {
            return configuration
        }
    }
}

private extension ActivityViewContext where Attributes == PrebolusTimerAttributes {
    var isFinished: Bool { state.isFinished(isStale: isStale) }
}

/// "14:55", counting down; "0:00" once finished.
private struct PrebolusTimerCountdownText: View {
    let context: ActivityViewContext<PrebolusTimerAttributes>

    var body: some View {
        if context.isFinished {
            Text("0:00")
                .monospacedDigit()
        } else {
            Text(timerInterval: context.state.startDate ... context.state.endDate, countsDown: true)
                .monospacedDigit()
        }
    }
}

/// "remaining of 15 min pre-bolus timer", with "remaining" heavier, as on the Home card. Capitalised when it starts
/// a line rather than following the countdown.
private struct PrebolusTimerSubtitle: View {
    let context: ActivityViewContext<PrebolusTimerAttributes>
    var startsLine = false

    var body: some View {
        Group {
            if context.isFinished {
                Text("Pre-bolus timer finished", comment: "Live Activity once the pre-bolus timer has ended")
                    .fontWeight(.semibold)
            } else {
                (
                    startsLine
                        ? Text("Remaining", comment: "Pre-bolus timer Live Activity, starting the line below the countdown")
                        : Text("remaining", comment: "Pre-bolus timer card")
                )
                .fontWeight(.semibold)
                + Text(" ")
                + Text(
                    "of \(context.attributes.durationMinutes) min pre-bolus timer",
                    comment: "Pre-bolus timer card: the timer length after 'remaining'"
                )
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

private struct PrebolusTimerBar: View {
    let context: ActivityViewContext<PrebolusTimerAttributes>
    private static let height: CGFloat = 6

    var body: some View {
        // iOS animates this between the two dates without Trio running
        ProgressView(
            timerInterval: context.state.startDate ... context.state.endDate,
            countsDown: true,
            label: { EmptyView() },
            currentValueLabel: { EmptyView() }
        )
        .progressViewStyle(.linear)
        .tint(PrebolusTimerStyle.tint)
        // iOS draws this bar 4 pt tall over a faint track of its own. Scaled to the Home card's 6 pt, and over this
        // lighter layer, the two tracks together match the Home card's.
        .scaleEffect(x: 1, y: Self.height / 4)
        .frame(height: Self.height)
        .background(Color.primary.opacity(0.08))
        .clipShape(Capsule())
        .opacity(context.isFinished ? 0 : 1)
    }
}

/// The Lock Screen card on iPhone; on Apple Watch, its rows stacked to fit the narrower screen.
private struct PrebolusTimerActivityView: View {
    @Environment(\.isWatchOS) private var isWatchOS
    let context: ActivityViewContext<PrebolusTimerAttributes>

    var body: some View {
        if isWatchOS {
            PrebolusTimerWatchView(context: context)
                .addLiveActivityModifiers(isWatchOS: true)
        } else {
            PrebolusTimerLockScreenView(context: context)
                .addLiveActivityModifiers(isWatchOS: false)
        }
    }
}

private struct PrebolusTimerWatchView: View {
    let context: ActivityViewContext<PrebolusTimerAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "timer")
                    .font(.title3)
                    .foregroundStyle(PrebolusTimerStyle.tint)
                PrebolusTimerCountdownText(context: context)
                    .font(.title2).fontWeight(.bold).fontDesign(.rounded)
            }
            PrebolusTimerSubtitle(context: context, startsLine: true)
            PrebolusTimerBar(context: context)
        }
    }
}

private struct PrebolusTimerLockScreenView: View {
    let context: ActivityViewContext<PrebolusTimerAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "timer")
                    .font(.title3)
                    .foregroundStyle(PrebolusTimerStyle.tint)
                // A live countdown fills the row, and .fixedSize() on it next to the live bar crashes the iOS 27
                // renderer, so hidden text of the same width sets its width instead.
                Text(verbatim: context.state.showsTwoMinuteDigits(isStale: context.isStale) ? "00:00" : "0:00")
                    .monospacedDigit()
                    .hidden()
                    .overlay(alignment: .leading) { PrebolusTimerCountdownText(context: context) }
                    .font(.title2).fontWeight(.bold).fontDesign(.rounded)
                PrebolusTimerSubtitle(context: context)
                Spacer(minLength: 0)
            }
            PrebolusTimerBar(context: context)
        }
        // The countdown's line leaves about 6 pt above its digits, so the digits sit about 20 pt below the top edge,
        // as a notification's title does. Match that space below the bar.
        .padding(.bottom, 6)
    }
}
