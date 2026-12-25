import Foundation

/// When the CGM changed the sensor Trio reads for another one that was already running.
///
/// The G6 plugin can read two transmitters and change which of them Trio gets its glucose from. There is no gap
/// then: the next reading comes from another sensor, five minutes after the last one. Two sensors on one person
/// differ by a few mg/dL at best and by tens at worst, so the step from one to the other is not a change in
/// glucose, and nothing that reads a trend may take it for one. From the date kept here:
///
/// - The loop waits until the new sensor has given two readings (`holdReason`).
/// - Glucose deltas, for the algorithm and for the rate alarms, come from the new sensor's readings only
///   (`currentSensorReadings`). This is oref's own rule, "only use data from the same device as the most recent
///   BG data point", which Trio's port did not have a use for until now.
/// - Smoothing starts again at the change (`BaseFetchGlucoseManager`).
///
/// `PluginSource` keeps the date in step with the plugin, which saves it in its own state. Readings of the sensor
/// that is not read never reach Trio at all; this is only about the moment the two change places.
enum GlucoseSensorSwitch {
    /// Readings further apart than this are not compared by anything: the algorithm's longest delta looks back
    /// 42.5 minutes.
    static let window: TimeInterval = 45 * 60

    /// Readings of the new sensor the loop waits for: two make a delta.
    static let requiredReadings = 2

    /// Posted when a change of sensor was recorded; the note for followers waits in `takePendingNote`.
    static let didChangeNotification = Notification.Name("GlucoseSensorSwitch.didChange")

    private static let dateKey = "GlucoseSensorSwitch.date"
    private static let lock = NSLock()
    private static var cachedDate: Date?
    private static var didLoad = false
    private static var requester: String?

    /// Who asked for the change that is about to happen, when it was asked for remotely. Read once, by whoever
    /// writes the change down.
    static var requestedBy: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            let name = requester
            requester = nil
            return name
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            requester = newValue
        }
    }

    private static let pendingNoteKey = "GlucoseSensorSwitch.pendingNote"
    private static let pendingNoteDateKey = "GlucoseSensorSwitch.pendingNoteDate"
    private static let transmitterIDsKey = "GlucoseSensorSwitch.transmitterIDs"

    /// A note that is not worth sending any more: it would be dated when it is sent.
    static let pendingNoteLifetime: TimeInterval = 6 * 60 * 60

    /// Keeps the note for a change until Nightscout has it.
    static func keepPendingNote(_ note: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        UserDefaults.standard.set(note, forKey: pendingNoteKey)
        UserDefaults.standard.set(now, forKey: pendingNoteDateKey)
    }

    /// Takes the note that waits, so that one caller sends it. Give it back with `keepPendingNote` when that fails.
    static func takePendingNote(now: Date = Date()) -> (note: String, date: Date)? {
        lock.lock()
        defer { lock.unlock() }
        let defaults = UserDefaults.standard
        guard let note = defaults.string(forKey: pendingNoteKey) else { return nil }
        let date = defaults.object(forKey: pendingNoteDateKey) as? Date ?? now
        defaults.removeObject(forKey: pendingNoteKey)
        defaults.removeObject(forKey: pendingNoteDateKey)
        guard now.timeIntervalSince(date) < pendingNoteLifetime else { return nil }
        return (note, date)
    }

    /// The transmitters the CGM read lately, for log exports: their IDs are in the logs after they are removed.
    static var rememberedTransmitterIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return UserDefaults.standard.stringArray(forKey: transmitterIDsKey) ?? []
    }

    static func remember(transmitterIDs: [String]) {
        lock.lock()
        defer { lock.unlock() }
        var known = UserDefaults.standard.stringArray(forKey: transmitterIDsKey) ?? []
        let new = transmitterIDs.filter { !$0.isEmpty && !known.contains($0) }
        guard !new.isEmpty else { return }
        known.append(contentsOf: new)
        UserDefaults.standard.set(Array(known.suffix(8)), forKey: transmitterIDsKey)
    }

    /// The change in a sentence, for a Nightscout note.
    static func note(active: String, secondary: String?, requestedBy: String?) -> String {
        let how = requestedBy.map { "remotely by \($0)" } ?? "in Trio"
        let rest = secondary.map { " Transmitter \($0) is the secondary sensor." } ?? ""
        return "CGM sensor changed \(how): Trio now loops from transmitter \(active).\(rest)"
    }

    /// The start of the current sensor's readings: every stored reading before it is the other sensor's. Nil when
    /// no change was ever recorded.
    static var date: Date? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return cachedDate
    }

    /// Records a change of sensor. Nil and the date already kept are ignored.
    ///
    /// - Returns: whether `date` is a new change.
    @discardableResult static func record(_ date: Date?) -> Bool {
        guard let date else { return false }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        guard cachedDate != date else { return false }
        cachedDate = date
        UserDefaults.standard.set(date, forKey: dateKey)
        return true
    }

    /// Forgets the change. For tests.
    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        cachedDate = nil
        didLoad = true
        UserDefaults.standard.removeObject(forKey: dateKey)
    }

    private static func loadIfNeeded() {
        guard !didLoad else { return }
        cachedDate = UserDefaults.standard.object(forKey: dateKey) as? Date
        didLoad = true
    }

    /// The readings a trend may be taken from: those of the sensor that gave the newest one.
    ///
    /// With the newest reading from before the change, all of them are the old sensor's and all are returned. With
    /// the newest from after it, only the readings from after it are.
    static func currentSensorReadings<Reading>(
        _ readings: [Reading],
        since change: Date? = GlucoseSensorSwitch.date,
        date: (Reading) -> Date
    ) -> [Reading] {
        guard let change, let newest = readings.map(date).max(), newest >= change else {
            return readings
        }
        return readings.filter { date($0) >= change }
    }

    /// Why the loop waits, or nil when it need not.
    ///
    /// It waits while the change is recent, readings of the old sensor are close enough to be compared with, and
    /// the new sensor has not given two readings yet. That is one reading, about five minutes, when both sensors
    /// were being read; and no time at all when the old sensor had been silent for long, or when the new one was
    /// read for a while before the change.
    ///
    /// - Parameter readingDates: the dates of the recent CGM readings, in any order.
    static func holdReason(
        readingDates: [Date],
        since change: Date? = GlucoseSensorSwitch.date,
        now: Date = Date()
    ) -> String? {
        guard let change, now.timeIntervalSince(change) < window else { return nil }

        let ofNewSensor = readingDates.filter { $0 >= change }.count
        guard ofNewSensor < requiredReadings else { return nil }

        let ofOldSensor = readingDates.contains { $0 < change && change.timeIntervalSince($0) < window }
        guard ofOldSensor else { return nil }

        return ofNewSensor == 0
            ? "the glucose sensor was changed for another; waiting for its first two readings"
            : "the glucose sensor was changed for another; waiting for its second reading"
    }
}
