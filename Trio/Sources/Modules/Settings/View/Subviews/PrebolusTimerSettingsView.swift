import SwiftUI
import Swinject

struct PrebolusTimerSettingsView: BaseView {
    let resolver: Resolver

    @ObservedObject var state: Settings.StateModel

    @Environment(\.colorScheme) var colorScheme
    @Environment(AppState.self) var appState

    var body: some View {
        List {
            Section(
                footer: Text(
                    "Counts down after a bolus entered with carbs has been delivered, so you know when to eat. You get a notification when it ends."
                )
            ) {
                Toggle("Pre-bolus Timer", isOn: $state.prebolusTimerEnabled)
                if state.prebolusTimerEnabled {
                    Picker("Timer Length", selection: $state.prebolusTimerMinutes) {
                        ForEach(Array(PrebolusTimerRules.minutesRange), id: \.self) { minutes in
                            Text("\(minutes) min").tag(minutes)
                        }
                    }
                }
            }
            .listRowBackground(Color.chart)

            if state.prebolusTimerEnabled {
                AlarmAudioSection(
                    playsSound: $state.prebolusTimerPlaysSound,
                    soundFilename: $state.prebolusTimerSound,
                    offersSystemDefault: true
                )

                Section(
                    header: Text("Live Activity"),
                    footer: Text(
                        "Shows the countdown on the Lock Screen and in the Dynamic Island, whether or not the glucose Live Activity is on."
                    )
                ) {
                    Toggle("Show Countdown", isOn: $state.prebolusTimerLiveActivity)
                }
                .listRowBackground(Color.chart)

                Section(
                    footer: Text(
                        "Runs a one-minute timer without a bolus, starting after 10 seconds as if a bolus were delivering. It isn't logged to Nightscout."
                    )
                ) {
                    Button("Test Timer") { state.startPrebolusTimerTest() }
                }
                .listRowBackground(Color.chart)
            }
        }
        .listSectionSpacing(sectionSpacing)
        // the first section has no header, so give it the room a header would
        .contentMargins(.top, 20, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .onAppear(perform: configureView)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Pre-bolus Timer")
        .navigationBarTitleDisplayMode(.automatic)
    }
}
