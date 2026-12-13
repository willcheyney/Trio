import SwiftUI

/// The running pre-bolus timer: the countdown inside a ring that empties as it runs, the size and place of the
/// glucose bobble. Tapping offers to cancel it.
struct PrebolusTimerWatchView: View {
    let state: WatchState
    let run: PrebolusTimerRun

    @State private var isShowingOptions = false

    private let ringWidth: CGFloat = 8

    var body: some View {
        VStack {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = run.remaining(at: context.date)

                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.15), lineWidth: ringWidth)

                    Circle()
                        .trim(from: 0, to: run.remainingFraction(at: context.date))
                        .stroke(PrebolusTimerStyle.tint, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 1), value: remaining)

                    Text(PrebolusTimerRules.clockString(remaining))
                        .font(.title).fontWeight(.bold).fontDesign(.rounded)
                        .monospacedDigit()
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .padding(.horizontal, ringWidth * 1.5)
                }
                .frame(width: state.deviceType.bobbleDiameter, height: state.deviceType.bobbleDiameter)
                .contentShape(Circle())
                .onTapGesture { isShowingOptions = true }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Pre-bolus timer"))
                .accessibilityValue(Text(PrebolusTimerRules.clockString(remaining)))
                .accessibilityAddTraits(.isButton)
            }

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
