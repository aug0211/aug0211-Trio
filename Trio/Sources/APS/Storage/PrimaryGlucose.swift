import CoreData
import Foundation

/// Smooth Glucose Value on or off, readable anywhere without injection: readings are drawn and
/// uploaded from many places. `BaseSettingsManager` keeps it in step with `TrioSettings.smoothGlucose`.
enum GlucoseSmoothing {
    private static let lock = NSLock()
    private static var enabledValue = false

    static var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return enabledValue
        }
        set {
            lock.lock()
            enabledValue = newValue
            lock.unlock()
        }
    }
}

/// Which value a reading's primary glucose is, as uploaded in a Nightscout entry's `sgvKind`.
enum GlucoseValueKind: String {
    /// The smoothed value.
    case smoothed
    /// The CGM's own value: smoothing is off, or there is no smoothed value for this reading
    /// (manual entries, sensor error codes, the first readings, after a gap).
    case raw
    /// Uploaded by the watch while the phone was away, so never smoothed.
    case rawWatch = "raw_watch"
}

/// With smoothing on, the smoothed reading is the reading: the loop doses from it, the bolus
/// calculators and alarms use it, Trio's screens show it, and Nightscout, Dexcom Share, Apple
/// Health and Tidepool receive it. The raw CGM value stays stored in `glucose` (the smoother's
/// input) and is shown as secondary information.
extension GlucoseStored {
    /// The value Trio treats as this reading. Read on the object's context queue.
    var primaryGlucose: Int16 {
        primaryGlucose(smoothing: GlucoseSmoothing.isEnabled)
    }

    func primaryGlucose(smoothing: Bool) -> Int16 {
        BaseGlucoseStorage.algorithmGlucoseValue(
            for: self,
            shouldSmoothGlucose: smoothing,
            roundingBehavior: BaseGlucoseStorage.algorithmRoundingBehavior
        )
    }

    /// Whether `primaryGlucose` is the smoothed value rather than the raw one.
    var primaryGlucoseKind: GlucoseValueKind {
        primaryGlucoseKind(smoothing: GlucoseSmoothing.isEnabled)
    }

    func primaryGlucoseKind(smoothing: Bool) -> GlucoseValueKind {
        guard smoothing, !isManual, let smoothed = smoothedGlucose, smoothed != 0 else { return .raw }
        return .smoothed
    }
}

extension Notification.Name {
    /// Posted when a smoothing pass ends and the readings it held may be uploaded.
    static let glucoseSmoothingDidFinish = Notification.Name("org.nightscout.Trio.glucoseSmoothingDidFinish")
}

/// Holds back the uploads (Nightscout, Dexcom Share, Apple Health, Tidepool) of CGM readings
/// stored while smoothing is on, until their smoothing pass has run, so each reading is uploaded
/// once, with the smoothed value the loop doses from.
///
/// Storing a reading saves it at once, and the uploads start on that save, before the smoother
/// has written `smoothedGlucose`. `FetchGlucoseManager` holds the readings' dates before storing
/// them and releases them once the pass ends; releasing posts `.glucoseSmoothingDidFinish`, which
/// starts the uploads again. A hold lapses after `maximumHold` in case a pass never ends, so a
/// reading can be late but never stuck. In memory only: a relaunch drops every hold.
final class GlucoseSmoothingGate {
    static let shared = GlucoseSmoothingGate()

    static let maximumHold: TimeInterval = 2 * 60

    private let lock = NSLock()
    /// Reading date → when it was held.
    private var held: [Date: Date] = [:]

    func hold(_ readingDates: [Date], now: Date = Date()) {
        guard !readingDates.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for date in readingDates {
            held[date] = now
        }
    }

    /// Releases the readings and, when any were held, posts `.glucoseSmoothingDidFinish`.
    func release(_ readingDates: [Date]) {
        guard !readingDates.isEmpty else { return }
        lock.lock()
        let released = readingDates.compactMap { held.removeValue(forKey: $0) }
        lock.unlock()
        guard !released.isEmpty else { return }
        Foundation.NotificationCenter.default.post(name: .glucoseSmoothingDidFinish, object: nil)
    }

    /// `readings` (oldest first) without the newest ones still waiting for their smoothing pass,
    /// for displays that keep showing the previous reading until the smoothed one is in.
    func withoutHeldNewest(_ readings: [GlucoseStored], now: Date = Date()) -> [GlucoseStored] {
        var end = readings.endIndex
        while end > readings.startIndex, isHeld(readings[end - 1].date, now: now) {
            end -= 1
        }
        return Array(readings[..<end])
    }

    /// Whether the reading dated `readingDate` is waiting for its smoothing pass.
    func isHeld(_ readingDate: Date?, now: Date = Date()) -> Bool {
        guard let readingDate else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let heldAt = held[readingDate] else { return false }
        guard now.timeIntervalSince(heldAt) < Self.maximumHold else {
            held[readingDate] = nil
            return false
        }
        return true
    }
}
