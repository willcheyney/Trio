import SwiftUI
import WidgetKit

// MARK: - Timeline Entry

struct TrioWatchComplicationEntry: TimelineEntry {
    let date: Date
    /// Latest glucose as the watch app displays it, e.g. "6.7"; nil before the first reading arrives.
    let glucose: String?
    /// Raw trend of the latest reading, e.g. "Flat" or "FortyFiveUp".
    let trend: String?
    /// Change from the previous reading as the watch app displays it, e.g. "+0.1".
    let delta: String?
    /// Trio's glucose colour for the latest reading, as a hex string.
    let colorHex: String?
    let readingDate: Date?
    /// A pre-bolus timer running at `date`, shown in place of the reading.
    var prebolusTimer: PrebolusTimerRun?

    /// A reading older than this is shown as stale.
    static let staleAfter: TimeInterval = 20 * 60
    /// A reading older than this is not shown at all.
    static let expiredAfter: TimeInterval = 60 * 60

    var age: TimeInterval? { readingDate.map { max(0, date.timeIntervalSince($0)) } }
    var isStale: Bool { (age ?? .infinity) >= Self.staleAfter }
    var isExpired: Bool { (age ?? .infinity) >= Self.expiredAfter }

    var glucoseText: String {
        guard let glucose, !isExpired else { return "--" }
        return glucose
    }

    /// Empty once the reading has expired: "--" says enough on its own.
    var ageText: String {
        guard let age, !isExpired else { return "" }
        let minutes = Int(age / 60)
        return minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h"
    }

    var deltaText: String {
        guard !isStale, let delta, delta != "--" else { return "" }
        return delta
    }

    /// Colour of the trend dot: Trio's glucose colour, grey when there is none.
    var dotColor: Color {
        guard let colorHex, !colorHex.isEmpty else { return .gray }
        var rgb: UInt64 = 0
        Scanner(string: colorHex.replacingOccurrences(of: "#", with: "")).scanHexInt64(&rgb)
        return Color(
            red: Double((rgb & 0xFF0000) >> 16) / 255,
            green: Double((rgb & 0x00FF00) >> 8) / 255,
            blue: Double(rgb & 0x0000FF) / 255
        )
    }

    /// The countdown's span; before delivery ends it holds at the full length.
    var prebolusCountdown: ClosedRange<Date>? {
        guard let run = prebolusTimer, date >= run.startDate else { return nil }
        return run.startDate ... run.endDate
    }

    /// Position of the trend dot around the right side of the ring: 0° at 3 o'clock, -90° at 12.
    var trendAngle: Double? {
        guard !isStale else { return nil }
        switch trend {
        case "DoubleUp",
             "SingleUp",
             "TripleUp": return -90
        case "FortyFiveUp": return -45
        case "Flat": return 0
        case "FortyFiveDown": return 45
        case "DoubleDown",
             "SingleDown",
             "TripleDown": return 90
        default: return nil
        }
    }
}

// MARK: - Provider

struct TrioWatchComplicationProvider: TimelineProvider {
    func placeholder(in _: Context) -> TrioWatchComplicationEntry {
        TrioWatchComplicationEntry(
            date: Date(),
            glucose: "6.7",
            trend: "Flat",
            delta: "+0.1",
            colorHex: "#4CD964",
            readingDate: Date()
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (TrioWatchComplicationEntry) -> Void) {
        let entry = loadEntry(at: Date())
        completion(context.isPreview && entry.glucose == nil ? placeholder(in: context) : entry)
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<TrioWatchComplicationEntry>) -> Void) {
        let now = Date()
        let latest = loadEntry(at: now)

        // While a pre-bolus timer runs, an entry every 10 seconds steps its ring down; the countdown text runs
        // by itself. The reading comes back at the timer's end.
        var timerEntries: [TrioWatchComplicationEntry] = []
        var readingsFrom = now
        if let run = latest.prebolusTimer {
            timerEntries = stride(from: 10.0, to: run.endDate.timeIntervalSince(now), by: 10).map {
                loadEntry(at: now.addingTimeInterval($0))
            }
            readingsFrom = run.endDate
        }

        // One entry per minute keeps the reading's age current without using up WidgetKit's reload budget.
        // The watch app reloads the timeline when a new reading arrives; .atEnd is the fallback.
        let start = latest.readingDate ?? readingsFrom
        let elapsedMinutes = max(0, Int(readingsFrom.timeIntervalSince(start) / 60))
        let readingEntries = (1 ... 30).map {
            loadEntry(at: start.addingTimeInterval(Double(elapsedMinutes + $0) * 60))
        }
        completion(Timeline(entries: [latest] + timerEntries + readingEntries, policy: .atEnd))
    }

    /// Reads the latest reading the watch app shared through the App Group.
    private func loadEntry(at date: Date) -> TrioWatchComplicationEntry {
        guard let suiteName = Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String,
              let defaults = UserDefaults(suiteName: suiteName),
              let glucose = defaults.string(forKey: "complication.glucose")
        else {
            return TrioWatchComplicationEntry(date: date, glucose: nil, trend: nil, delta: nil, colorHex: nil, readingDate: nil)
        }
        let timestamp = defaults.double(forKey: "complication.date")
        let run = defaults.data(forKey: "complication.prebolusTimer")
            .flatMap { try? JSONDecoder().decode(PrebolusTimerRun.self, from: $0) }
        return TrioWatchComplicationEntry(
            date: date,
            glucose: glucose,
            trend: defaults.string(forKey: "complication.trend"),
            delta: defaults.string(forKey: "complication.delta"),
            colorHex: defaults.string(forKey: "complication.color"),
            readingDate: timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil,
            prebolusTimer: run.flatMap { date < $0.endDate ? $0 : nil }
        )
    }
}

// MARK: - Views

//// Displayed View Wrapper
struct TrioWatchComplicationEntryView: View {
    @Environment(\.widgetFamily) private var widgetFamily

    var entry: TrioWatchComplicationEntry

    var body: some View {
        switch widgetFamily {
        case .accessoryCircular:
            if let run = entry.prebolusTimer {
                PrebolusTimerCircularView(entry: entry, run: run)
            } else {
                TrioAccessoryCircularView(entry: entry)
            }
        #if os(watchOS)
            case .accessoryCorner:
                if let run = entry.prebolusTimer {
                    PrebolusTimerCornerView(entry: entry, run: run)
                } else {
                    TrioAccessoryCornerView(entry: entry)
                }
        #endif
        default:
            Image("ComplicationIcon")
                .widgetAccentable()
                .widgetBackground(backgroundView: Color.clear)
        }
    }
}

#if os(watchOS)
    /// Corner Complication
    struct TrioAccessoryCornerView: View {
        var entry: TrioWatchComplicationProvider.Entry

        var body: some View {
            // No explicit size: watchOS gives corner content its own large size, the same one Apple's battery and
            // temperature corners use, so the reading balances with them.
            Text(entry.glucoseText)
                .fontDesign(.rounded)
                .fontWeight(.semibold)
                .foregroundStyle(entry.isStale ? .secondary : .primary)
                .widgetCurvesContent()
                .widgetLabel {
                    if entry.readingDate == nil {
                        Text("Trio")
                    } else if !entry.ageText.isEmpty {
                        Text("\(entry.ageText) ago")
                    }
                }
                .widgetBackground(backgroundView: Color.clear)
        }
    }
#endif

/// The circular complication's ring and trend dot, shared by its glucose and pre-bolus timer faces.
struct ComplicationRing {
    let size: CGFloat

    var width: CGFloat { size * 0.1073 }
    var dotDiameter: CGFloat { size * 0.13 }
    var dotOutline: CGFloat { size * 0.028 }
    /// As in Apple's gauge complications, the ring sits just inside the edge so the dot, which is wider than the
    /// ring, can be centred on it without watchOS clipping its outline at the complication's edge.
    var inset: CGFloat { dotDiameter / 2 + dotOutline / 2 }
}

/// Circular Complication: a ring the size of the system's ring complications, with the reading's age,
/// value and change inside, and a dot in Trio's glucose colour that moves round the right of the ring
/// to show the trend. Proportions follow the Trio designs, drawn at 50 pt.
struct TrioAccessoryCircularView: View {
    var entry: TrioWatchComplicationProvider.Entry

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let ring = ComplicationRing(size: size)
            let ringWidth = ring.width
            let dotDiameter = ring.dotDiameter
            let dotOutline = ring.dotOutline
            let ringInset = ring.inset
            let ringColor = entry.isStale ? Color.gray : entry.dotColor

            ZStack {
                Circle()
                    .inset(by: ringInset)
                    .stroke(ringColor.opacity(0.22), lineWidth: ringWidth)

                Text(entry.ageText)
                    .font(.system(size: size * 0.14, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .offset(y: -size * 0.25)

                // Same font, weight and size as the reading in Apple's circular complications on the Modular Ultra
                // face (temperature, battery), measured from a screenshot: SF Compact semibold at 39.5% of the width.
                Text(entry.glucoseText)
                    .font(.system(size: size * 0.395, weight: .semibold))
                    .tracking(-size * 0.014)
                    .foregroundStyle(entry.isStale ? Color.gray : Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF2 / 255))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .frame(width: size * 0.74)

                Text(entry.deltaText)
                    .font(.system(size: size * 0.14, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .offset(y: size * 0.25)

                if let angle = entry.trendAngle {
                    Circle()
                        .fill(entry.dotColor)
                        .overlay(Circle().stroke(Color.black, lineWidth: dotOutline))
                        .frame(width: dotDiameter, height: dotDiameter)
                        // Centre the dot on the ring, then swing it round to the trend's position.
                        .offset(x: size / 2 - ringInset)
                        .rotationEffect(.degrees(angle))
                        .widgetAccentable()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .widgetBackground(backgroundView: Color.clear)
    }
}

/// The countdown of a running pre-bolus timer: the time left, holding at the full length until the bolus has been
/// delivered, then counted down by watchOS itself.
private struct PrebolusCountdownText: View {
    let entry: TrioWatchComplicationEntry
    let run: PrebolusTimerRun

    var body: some View {
        if let countdown = entry.prebolusCountdown {
            Text(timerInterval: countdown, countsDown: true)
        } else {
            Text(PrebolusTimerRules.clockString(run.duration))
        }
    }
}

#if os(watchOS)
    /// Corner Complication while a pre-bolus timer runs: the countdown on its own.
    struct PrebolusTimerCornerView: View {
        let entry: TrioWatchComplicationEntry
        let run: PrebolusTimerRun

        var body: some View {
            PrebolusCountdownText(entry: entry, run: run)
                .fontDesign(.rounded)
                .fontWeight(.semibold)
                .widgetCurvesContent()
                .widgetBackground(backgroundView: Color.clear)
        }
    }
#endif

/// Circular Complication while a pre-bolus timer runs: the countdown inside the glucose ring, which empties in the
/// timer's colour as it runs, as on the watch app's timer page.
struct PrebolusTimerCircularView: View {
    let entry: TrioWatchComplicationEntry
    let run: PrebolusTimerRun

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let ring = ComplicationRing(size: size)
            let ringWidth = ring.width
            let ringInset = ring.inset

            ZStack {
                Circle()
                    .inset(by: ringInset)
                    .stroke(PrebolusTimerStyle.tint.opacity(0.22), lineWidth: ringWidth)

                Circle()
                    .inset(by: ringInset)
                    .trim(from: 0, to: run.remainingFraction(at: entry.date))
                    .stroke(PrebolusTimerStyle.tint, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()

                PrebolusCountdownText(entry: entry, run: run)
                    .font(.system(size: size * 0.3, weight: .semibold))
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF2 / 255))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .frame(width: size * 0.7)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .widgetBackground(backgroundView: Color.clear)
    }
}

// MARK: - Widget Configuration

@main struct TrioWatchComplication: Widget {
    let kind: String = "TrioWatchComplication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: TrioWatchComplicationProvider()) { entry in
            TrioWatchComplicationEntryView(entry: entry)
        }
        .configurationDisplayName("Trio")
        .description("Your latest glucose reading, its age and trend, or a running pre-bolus timer")
        .supportedFamilies(supportedFamilies)
    }

    private var supportedFamilies: [WidgetFamily] {
        #if os(watchOS)
            return [.accessoryCorner, .accessoryCircular]
        #else
            return [.accessoryCircular]
        #endif
    }
}

extension View {
    func widgetBackground(backgroundView: some View) -> some View {
        if #available(watchOS 10.0, iOSApplicationExtension 17.0, iOS 17.0, *) {
            return containerBackground(for: .widget) {
                backgroundView
            }
        } else {
            return background(backgroundView)
        }
    }
}
