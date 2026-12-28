import Foundation

/// A remote bolus that arrives while the pump delivers another bolus.
///
/// A pump delivers one bolus at a time, and slowly: an SMB of half a unit keeps an Omnipod busy for twenty seconds.
/// A remote bolus that arrived in that time was refused. It now waits for the pump, and then delivers what is left of
/// the request: when the sender could not have known of the bolus that was running, that bolus is insulin they did
/// not count on, and it is taken off. When they did know of it, they asked for theirs on top, and get all of it.
enum RemoteBolusWait {
    /// The longest a remote bolus waits for the pump.
    static let timeout: TimeInterval = 90
    static let pollInterval: TimeInterval = 1
    /// How long the pump may take to say what it is delivering, after it said that it delivers.
    static let doseTimeout: TimeInterval = 3

    /// The bolus to deliver once the pump is free.
    ///
    /// - Parameters:
    ///   - running: the programmed units of the bolus that was being delivered.
    ///   - increment: the pump's bolus step. The result is rounded down to it, never up.
    static func remainder(
        requested: Decimal,
        running: Decimal,
        runningIsUnknownToSender: Bool,
        increment: Decimal
    ) -> Decimal {
        guard runningIsUnknownToSender else { return requested }
        let left = requested - running
        guard left > 0 else { return 0 }
        guard increment > 0 else { return left }
        var steps = left / increment
        var wholeSteps = Decimal()
        NSDecimalRound(&wholeSteps, &steps, 0, .down)
        return wholeSteps * increment
    }

    /// What happened, for the sender and for Nightscout.
    ///
    /// - Parameter delivered: the bolus handed to the pump; nil when the pump stayed busy and none was.
    static func note(
        sender: String,
        requested: Decimal,
        running: Decimal,
        runningIsAutomatic: Bool,
        runningIsUnknownToSender: Bool,
        delivered: Decimal?
    ) -> String {
        let other = "\(runningIsAutomatic ? "An SMB" : "A bolus") of \(format(running)) U was in progress"
        let from = "Remote bolus from \(sender): \(format(requested)) U requested."
        guard let delivered else {
            return "\(from) \(other) and the pump stayed busy for \(Int(timeout)) seconds. No bolus delivered."
        }
        guard runningIsUnknownToSender else {
            return "\(from) \(other), which the sender had seen. Delivered \(format(delivered)) U after it finished."
        }
        guard delivered > 0 else {
            return "\(from) \(other), which the sender had not seen, and covers the request. No bolus delivered."
        }
        return "\(from) \(other), which the sender had not seen. Delivered \(format(delivered)) U after it finished."
    }

    static func format(_ units: Decimal) -> String {
        var value = units
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 2, .plain)
        return NSDecimalNumber(decimal: rounded).stringValue
    }
}

/// Notes for the Nightscout entries of boluses that were changed on their way to the pump: kept from the moment
/// the bolus is handed over until its entry has been uploaded, which is within a second or two.
final class RemoteBolusNotes {
    static let shared = RemoteBolusNotes()

    /// A manual bolus that starts this long before, or this long after, a note was kept is the bolus it is for.
    static let earliest: TimeInterval = -10
    static let latest: TimeInterval = 120
    /// The entry of a bolus is uploaded again as the bolus proceeds; the note stays for that.
    static let lifetime: TimeInterval = 15 * 60

    private let lock = NSLock()
    private var notes: [(text: String, date: Date)] = []

    func keep(_ text: String, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        notes.removeAll { date.timeIntervalSince($0.date) > Self.lifetime }
        notes.append((text, date))
    }

    func remove(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        notes.removeAll { $0.text == text }
    }

    /// The note for a manual bolus that started at `start`.
    func note(forManualBolusAt start: Date, now: Date = Date()) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return notes.last { note in
            let offset = start.timeIntervalSince(note.date)
            return offset >= Self.earliest && offset <= Self.latest && now.timeIntervalSince(note.date) <= Self.lifetime
        }?.text
    }
}
