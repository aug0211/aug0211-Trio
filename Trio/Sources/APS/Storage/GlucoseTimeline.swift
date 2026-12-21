import Foundation

/// When each step of a new CGM reading happened, from the sensor's timestamp to Nightscout's
/// answer, for one log line per reading:
///
///     Glucose timing, reading 12:00:03: received +2.1 s, saved +2.2 s, smoothed +2.6 s,
///     upload started +3.0 s, Nightscout checked +3.4 s, uploaded +3.9 s
///
/// Each time is how long after the reading's own (sensor) timestamp the step finished. Only
/// readings that arrive live are tracked, so backfill does not flood the log. In memory only.
final class GlucoseTimeline {
    static let shared = GlucoseTimeline()

    enum Step: Int, CaseIterable, Comparable {
        /// The CGM handed the reading to Trio.
        case received
        /// Stored in Core Data.
        case saved
        /// Its smoothing pass finished (smoothing on only).
        case smoothed
        /// The Nightscout upload of it started.
        case uploadStarted
        /// Nightscout answered the check for readings it already has (the watch's uploads).
        case nightscoutChecked
        /// Nightscout accepted the upload.
        case uploaded

        static func < (lhs: Step, rhs: Step) -> Bool { lhs.rawValue < rhs.rawValue }

        var label: String {
            switch self {
            case .received: return "received"
            case .saved: return "saved"
            case .smoothed: return "smoothed"
            case .uploadStarted: return "upload started"
            case .nightscoutChecked: return "Nightscout checked"
            case .uploaded: return "uploaded"
            }
        }
    }

    /// A reading this old when it arrives is backfill, not a live reading.
    static let liveReadingAge: TimeInterval = 2 * 60
    private static let keep = 20

    private let lock = NSLock()
    /// Reading date → when each step finished.
    private var steps: [Date: [Step: Date]] = [:]

    /// Starts tracking the live readings among `readingDates`.
    func received(_ readingDates: [Date], now: Date = Date()) {
        let live = readingDates.filter { now.timeIntervalSince($0) < Self.liveReadingAge }
        guard !live.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for date in live where steps[date] == nil {
            steps[date] = [.received: now]
        }
        if steps.count > Self.keep {
            for date in steps.keys.sorted().prefix(steps.count - Self.keep) {
                steps[date] = nil
            }
        }
    }

    /// Records `step` for the tracked readings among `readingDates`.
    func mark(_ step: Step, _ readingDates: [Date], now: Date = Date()) {
        guard !readingDates.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for date in readingDates where steps[date] != nil && steps[date]?[step] == nil {
            steps[date]?[step] = now
        }
    }

    /// Records the upload and logs, then forgets, each tracked reading among `readingDates`.
    func uploaded(_ readingDates: [Date], now: Date = Date()) {
        mark(.uploaded, readingDates, now: now)
        lock.lock()
        let finished = readingDates.compactMap { date in steps.removeValue(forKey: date).map { (date, $0) } }
        lock.unlock()
        for (date, readingSteps) in finished.sorted(by: { $0.0 < $1.0 }) {
            info(.cgm, Self.describe(readingDate: date, steps: readingSteps))
        }
    }

    static func describe(readingDate: Date, steps: [Step: Date]) -> String {
        let parts = Step.allCases.compactMap { step -> String? in
            steps[step].map { "\(step.label) +" + String(format: "%.1f", $0.timeIntervalSince(readingDate)) + " s" }
        }
        let time = readingDate.formatted(date: .omitted, time: .standard)
        return "Glucose timing, reading \(time): " + parts.joined(separator: ", ")
    }
}
