import Combine
import CoreData
import Foundation
import G6SensorKit
import G7SensorKit
import LoopKit

/// Sends readings to Dexcom Share with the value Trio treats as each reading: the smoothed value
/// when Smooth Glucose Value is on, the CGM's value otherwise.
///
/// The G7 and G6 plugins upload to Share in direct mode, once signed in to Share in their
/// settings. Trio's patches stop them uploading the sensor's values on arrival and give them
/// `uploadToShare(_:)` instead. This class calls it with each stored CGM reading, once the
/// reading's smoothing pass has run (`GlucoseSmoothingGate`), so every reading goes up once,
/// with the value the loop dosed from, and is not changed afterwards. In passive mode the
/// Dexcom app uploads, the plugins report `isUploadingToShare` false and nothing is sent; that
/// is also the only mode `DexcomShareFallback` reads Share in, so Trio never reads back what it
/// uploaded.
///
/// Runs on the `PluginSource` process queue, the CGM manager's delegate queue.
final class DexcomShareUploadRelay {
    /// The plugins keep at most a day of readings waiting.
    private static let oldestReadingAge: TimeInterval = 24 * 60 * 60
    /// With no watermark for the uploading device (first run, a new sensor, another CGM or Share
    /// account), only readings this recent are sent, so older ones never go up under its serial.
    private static let freshStartAge: TimeInterval = 15 * 60
    private static let relayedThroughKey = "DexcomShareUploadRelay.relayedThrough"
    private static let relayedForKey = "DexcomShareUploadRelay.relayedFor"

    private weak var source: PluginSource?
    private let processQueue: DispatchQueue
    private var subscriptions = Set<AnyCancellable>()

    // Only touched on `processQueue`
    private var isRelaying = false
    private var relayAgain = false

    /// The newest reading handed to the plugin, and the uploading device it went to.
    private var relayedThrough: Date? {
        get { UserDefaults.standard.object(forKey: Self.relayedThroughKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.relayedThroughKey) }
    }

    private var relayedFor: String? {
        get { UserDefaults.standard.string(forKey: Self.relayedForKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.relayedForKey) }
    }

    init(source: PluginSource, processQueue: DispatchQueue, glucoseStorage: GlucoseStorage) {
        self.source = source
        self.processQueue = processQueue

        // New readings; with smoothing on they are still held and wait for the next trigger.
        glucoseStorage.updatePublisher
            .sink { [weak self] _ in self?.relay() }
            .store(in: &subscriptions)
        // The smoothing pass for the held readings has run.
        Foundation.NotificationCenter.default.publisher(for: .glucoseSmoothingDidFinish)
            .sink { [weak self] _ in self?.relay() }
            .store(in: &subscriptions)
    }

    private enum Uploader {
        case g7(G7CGMManager)
        case g6(G6SensorKit.G6CGMManager)

        /// The Share account and device serial the readings go up under.
        var identity: String {
            switch self {
            case let .g7(manager):
                let state = manager.state
                return "g7|\(state.shareUsername ?? "")|\(state.transmitterVersion?.serialNumberString ?? "")"
            case let .g6(manager):
                let state = manager.state
                return "g6|\(state.shareUsername ?? "")|\(state.shareReceiverSerial ?? "")"
            }
        }

        /// No reading before this belongs to the current sensor.
        var sensorStart: Date? {
            switch self {
            case let .g7(manager): return manager.state.activatedAt
            case .g6: return nil
            }
        }
    }

    /// The plugin that uploads, or nil when none does.
    private var uploader: Uploader? {
        if let manager = source?.cgmManager as? G7CGMManager, manager.isUploadingToShare {
            return .g7(manager)
        }
        if let manager = source?.cgmManager as? G6SensorKit.G6CGMManager, manager.isUploadingToShare {
            return .g6(manager)
        }
        return nil
    }

    func relay() {
        processQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isRelaying else {
                self.relayAgain = true
                return
            }
            guard let uploader = self.uploader else { return }
            self.isRelaying = true
            let now = Date()
            let watermark = self.relayedFor == uploader.identity ? self.relayedThrough : nil
            let after = max(
                watermark ?? now.addingTimeInterval(-Self.freshStartAge),
                now.addingTimeInterval(-Self.oldestReadingAge),
                uploader.sensorStart ?? .distantPast
            )
            Task {
                let readings = await Self.readyReadings(after: after)
                self.processQueue.async {
                    self.send(readings)
                    self.isRelaying = false
                    if self.relayAgain {
                        self.relayAgain = false
                        self.relay()
                    }
                }
            }
        }
    }

    private func send(_ readings: [ShareValue]) {
        dispatchPrecondition(condition: .onQueue(processQueue))
        guard let last = readings.last, let uploader = self.uploader else { return }
        switch uploader {
        case let .g7(manager):
            manager.uploadToShare(readings.map { G7ShareReading(date: $0.date, glucose: $0.glucose, trend: $0.trend) })
        case let .g6(manager):
            manager.uploadToShare(readings.map { G6ShareReading(date: $0.date, glucose: $0.glucose, trend: $0.trend) })
        }
        relayedThrough = last.date
        relayedFor = uploader.identity
        debug(.cgm, "Dexcom Share: \(readings.count) reading(s) through \(last.date) handed to the CGM's uploader")
    }

    struct ShareValue: Equatable {
        let date: Date
        let glucose: Int
        let trend: GlucoseTrend?
    }

    /// Stored CGM readings after `after`, oldest first, up to the first one still waiting for its
    /// smoothing pass: a later reading is not sent ahead of it, as each goes up once, in order.
    private static func readyReadings(after: Date) async -> [ShareValue] {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "DexcomShareUploadRelay.readyReadings"
        let smoothing = GlucoseSmoothing.isEnabled
        do {
            let results = try await CoreDataStack.shared.fetchEntitiesAsync(
                ofType: GlucoseStored.self,
                onContext: context,
                predicate: NSPredicate(format: "date > %@ AND isManual == NO", after as NSDate),
                key: "date",
                ascending: true
            )
            return await context.perform {
                let readings = (results as? [GlucoseStored]) ?? []
                return readings
                    .prefix(while: { !GlucoseSmoothingGate.shared.isHeld($0.date) })
                    .compactMap { reading -> ShareValue? in
                        // sensor error codes are not readings
                        guard let date = reading.date, reading.glucose >= 39 else { return nil }
                        return ShareValue(
                            date: date,
                            glucose: Int(reading.primaryGlucose(smoothing: smoothing)),
                            trend: shareTrend(reading.directionEnum)
                        )
                    }
            }
        } catch {
            warning(.cgm, "Dexcom Share: fetching readings to upload failed", error: error)
            return []
        }
    }

    /// The CGM's arrow, in Share's terms.
    static func shareTrend(_ direction: BloodGlucose.Direction?) -> GlucoseTrend? {
        switch direction {
        case .doubleUp,
             .tripleUp: return .upUpUp
        case .singleUp: return .upUp
        case .fortyFiveUp: return .up
        case .flat: return .flat
        case .fortyFiveDown: return .down
        case .singleDown: return .downDown
        case .doubleDown,
             .tripleDown: return .downDownDown
        default: return nil
        }
    }
}
