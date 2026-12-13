import SwiftUI

/// The running pre-bolus timer: the countdown inside a ring that empties as it runs, the size and place of the
/// glucose bobble, labelled beneath. Tapping offers to cancel it.
struct PrebolusTimerWatchView: View {
    let state: WatchState
    let run: PrebolusTimerRun

    @State private var isShowingOptions = false

    var body: some View {
        VStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = run.remaining(at: context.date)

                ZStack {
                    CountdownRing(remainingFraction: run.remainingFraction(at: context.date))

                    Text(PrebolusTimerRules.clockString(remaining))
                        .font(.title).fontWeight(.bold).fontDesign(.rounded)
                        .monospacedDigit()
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .padding(.horizontal, CountdownRing.width * 1.5)
                }
                .frame(width: state.deviceType.bobbleDiameter, height: state.deviceType.bobbleDiameter)
                .contentShape(Circle())
                .onTapGesture { isShowingOptions = true }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Pre-bolus timer"))
                .accessibilityValue(Text(PrebolusTimerRules.clockString(remaining)))
                .accessibilityAddTraits(.isButton)
            }

            // styled like the snooze page's time left, in the same place
            Text("Pre-bolus")
                .font(.headline).fontDesign(.rounded)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog("Pre-bolus Timer", isPresented: $isShowingOptions) {
            Button("Cancel Timer", role: .destructive) {
                state.sendCancelPrebolusTimerRequest()
            }
        }
    }
}

/// A ring that empties clockwise from the top as time runs out, over a faint full-length track. Shared by the timer
/// and snooze pages.
struct CountdownRing: View {
    static let width: CGFloat = 8

    /// 1 when the time starts, 0 when it is up.
    let remainingFraction: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.15), lineWidth: Self.width)

            Circle()
                .trim(from: 0, to: remainingFraction)
                .stroke(PrebolusTimerStyle.tint, style: StrokeStyle(lineWidth: Self.width, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 1), value: remainingFraction)
        }
    }
}
