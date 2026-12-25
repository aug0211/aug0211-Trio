import AccuChekKit
import Combine
import EversenseKit
import Foundation
import G6SensorCore
import G6SensorKit
import G7SensorKit
import LibreLoop
import LibreTransmitter
import LoopKit
import LoopKitUI
import SyaiKit

final class PluginSource: GlucoseSource {
    private let processQueue = DispatchQueue(label: "CGMPluginSource.processQueue")
    private let glucoseStorage: GlucoseStorage!
    private let deviceLogStore: DeviceLogStore
    var glucoseManager: FetchGlucoseManager?

    let cgmDisplayState = CurrentValueSubject<CgmDisplayState?, Never>(nil)
    let cgmProgressHighlight = CurrentValueSubject<DeviceLifecycleProgress?, Never>(nil)

    var cgmManager: CGMManagerUI? {
        didSet { publishCGMStatus() }
    }

    /// Recovers Dexcom G6 readings that Bluetooth missed, from Dexcom Share.
    private var shareFallback: DexcomShareFallback?

    /// Sends readings to Dexcom Share, smoothed when smoothing is on, through the CGM's uploader.
    private var shareUploadRelay: DexcomShareUploadRelay?

    /// CGM readings dated further ahead of the phone's clock than this are dropped.
    fileprivate static let futureReadingTolerance: TimeInterval = 5 * 60

    /// CGM readings older than this are dropped. Real backfill reaches back hours, not a day.
    fileprivate static let oldestReadingAge: TimeInterval = 24 * 60 * 60

    var cgmHasValidSensorSession: Bool = false

    init(glucoseStorage: GlucoseStorage, glucoseManager: FetchGlucoseManager, deviceLogStore: DeviceLogStore) {
        self.glucoseStorage = glucoseStorage
        self.deviceLogStore = deviceLogStore
        self.glucoseManager = glucoseManager

        cgmManager = glucoseManager.cgmManager
        cgmManager?.delegateQueue = processQueue
        cgmManager?.cgmManagerDelegate = self
        // didSet doesn't fire from the defining class's own init.
        publishCGMStatus()
        syncSensorSwitch()

        shareFallback = DexcomShareFallback(
            source: self,
            processQueue: processQueue,
            glucoseStorage: glucoseStorage,
            deviceLogStore: deviceLogStore
        )
        shareUploadRelay = DexcomShareUploadRelay(
            source: self,
            processQueue: processQueue,
            glucoseStorage: glucoseStorage
        )
    }

    /// Republishes the manager's lifecycle/highlight to the subjects.
    /// Called from `cgmManager.didSet` and after delegate state updates.
    func publishCGMStatus() {
        if let highlight = cgmManager?.cgmStatusHighlight {
            cgmDisplayState.value = CgmDisplayState(
                localizedMessage: highlight.localizedMessage,
                imageName: highlight.imageName,
                status: CgmDisplayStatus.from(highlight.state)
            )
        } else {
            cgmDisplayState.value = nil
        }
        cgmProgressHighlight.value = cgmManager?.cgmLifecycleProgress
    }

    /// Keeps `GlucoseSensorSwitch` in step with the G6 plugin. The plugin can read two transmitters and change
    /// the one Trio reads for the other; it says since when in its state, and tells Trio of the change before
    /// it passes on the first reading of the other sensor.
    fileprivate func syncSensorSwitch() {
        guard let manager = cgmManager as? G6SensorKit.G6CGMManager else {
            NightscoutCGMSensors.current = nil
            return
        }

        // For followers: which sensor Trio loops from, and whether a second one could take over.
        let state = manager.state
        let standby = manager.standby?.state
        let secondaryReading = standby.flatMap { $0.hasCurrentReading() ? $0.latestReading : nil }
        NightscoutCGMSensors.current = NightscoutCGMSensors(
            active: state.transmitterID,
            activeSince: state.dosingSince,
            activeSessionStart: state.sensorStartDate,
            secondary: standby?.transmitterID,
            secondaryReady: secondaryReading != nil,
            secondaryGlucose: secondaryReading.map { Int($0.glucoseMgDL.rounded()) },
            secondaryDate: secondaryReading?.date
        )

        GlucoseSensorSwitch.remember(transmitterIDs: [state.transmitterID, standby?.transmitterID].compactMap { $0 })

        guard let date = state.dosingSince else { return }
        if GlucoseSensorSwitch.record(date) {
            info(
                .cgm,
                "The CGM now reads another sensor (transmitter \(state.transmitterID)), from \(date). The loop waits for two of its readings; glucose trends and smoothing start again from there"
            )
            // Followers hear of it at once: in a note, and in a device status that does not wait for the loop.
            NightscoutCGMSensors.hasUnannouncedChange = true
            let note = GlucoseSensorSwitch.note(
                active: state.transmitterID,
                secondary: standby?.transmitterID,
                requestedBy: GlucoseSensorSwitch.requestedBy
            )
            // Kept until Nightscout has it.
            GlucoseSensorSwitch.keepPendingNote(note)
            Foundation.NotificationCenter.default.post(name: GlucoseSensorSwitch.didChangeNotification, object: nil)
        }
    }

    /// Function that fetches blood glucose data
    /// This function combines two data fetching mechanisms (`callBLEFetch` and `fetchIfNeeded`) into a single publisher.
    /// It returns the first non-empty result from either of the sources within a 5-minute timeout period.
    /// If no valid data is fetched within the timeout, it returns an empty array.
    ///
    /// - Parameter timer: An optional `DispatchTimer` (not used in the function but can be used to trigger fetch logic).
    /// - Returns: An `AnyPublisher` that emits an array of `BloodGlucose` values or an empty array if an error occurs or the timeout is reached.
    func fetch(_: DispatchTimer?) -> AnyPublisher<[BloodGlucose], Never> {
        fetchIfNeeded()
            .filter { !$0.isEmpty }
            .first()
            .timeout(60 * 5, scheduler: processQueue, options: nil, customError: nil)
            .replaceError(with: [])
            .eraseToAnyPublisher()
    }

    func fetchIfNeeded() -> AnyPublisher<[BloodGlucose], Never> {
        Future<[BloodGlucose], Error> { [weak self] promise in
            guard let self = self else { return }
            self.processQueue.async {
                guard let cgmManager = self.cgmManager else { return }
                cgmManager.fetchNewDataIfNeeded { [weak self] _ in
                    // Ignore values returned from fetchNewDataIfNeeded since
                    // these come from share client and cause a race condition
                    // that causes the promise to complete before a CGM value
                    // has a chance to return. Dexcom G6 gaps are filled from
                    // Dexcom Share by `DexcomShareFallback` instead.
                    promise(.success([]))
                    self?.shareFallback?.fetchIfStale()
                }
            }
        }
        .replaceError(with: [])
        .replaceEmpty(with: [])
        .eraseToAnyPublisher()
    }

    deinit {
        // dexcomManager.transmitter.stopScanning()
    }
}

extension PluginSource: CGMManagerDelegate {
    func deviceManager(
        _ manager: LoopKit.DeviceManager,
        logEventForDeviceIdentifier deviceIdentifier: String?,
        type: LoopKit.DeviceLogEntryType,
        message: String,
        completion: ((Error?) -> Void)?
    ) {
        deviceLogStore.log(
            managerIdentifier: manager.pluginIdentifier,
            deviceIdentifier: deviceIdentifier,
            type: type,
            message: message,
            completion: completion
        )
    }

    /// Forwards CGMManager-issued alerts into the unified `TrioAlertManager`
    /// pipeline so they get the same in-app banner + UN scheduling + history
    /// logging treatment as everything else. Used to be a no-op; on
    /// dev-libre3 / LibreLoop builds that meant CGM-issued alerts (sensor
    /// failure, signal loss, expiry, etc.) silently dropped.
    nonisolated func issueAlert(_ alert: LoopKit.Alert) {
        processQueue.async { self.glucoseManager?.trioAlertManager?.issueAlert(alert) }
    }

    nonisolated func retractAlert(identifier: LoopKit.Alert.Identifier) {
        processQueue.async { self.glucoseManager?.trioAlertManager?.retractAlert(identifier: identifier) }
    }

    /// LoopKit asks this on reconnect to avoid re-issuing an alert that's
    /// still live. `TrioAlertManager` deduplicates downstream via its own
    /// throttler and live-alert table, so answering "no" here is safe — at
    /// worst we get one duplicate banner, which the throttler suppresses.
    func doesIssuedAlertExist(identifier _: LoopKit.Alert.Identifier) async throws -> Bool {
        false
    }

    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [LoopKit.PersistedAlert] {
        []
    }

    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [LoopKit.PersistedAlert] {
        []
    }

    /// LoopKit calls this when a manager itself decides an alert is no
    /// longer relevant. Mirror the action on our pipeline so the in-app
    /// banner, scheduled UN, and history all clear.
    nonisolated func recordRetractedAlert(_ alert: LoopKit.Alert, at _: Date) async throws {
        processQueue.async { self.glucoseManager?.trioAlertManager?.retractAlert(identifier: alert.identifier) }
    }

    /// Trio's watch reads a CGM itself from its shared configuration (`WatchCGMHost`), so the CGM may offer
    /// Read on Apple Watch.
    func supportsWatchDirectRead(for _: CGMManager) -> Bool { true }

    func cgmManagerWantsDeletion(_ manager: CGMManager) async {
        info(.cgm, "CGM \(manager.pluginIdentifier) requested removal")
        await glucoseManager?.deleteGlucoseSource()
    }

    func cgmManager(_: CGMManager, hasNew readingResult: CGMReadingResult) {
        processQueue.async { [weak self] in
            guard let self = self else { return }

            dispatchPrecondition(condition: .onQueue(self.processQueue))

            self.syncSensorSwitch()

            switch self.readCGMResult(readingResult: readingResult) {
            case let .success(glucose):
                GlucoseTimeline.shared.received(glucose.map(\.dateString))
                self.glucoseManager?.newGlucoseFromCgmManager(newGlucose: glucose)
            case let .failure(error):
                debug(.cgm, "CGM reading not usable: \(error.localizedDescription)")
            }

            self.glucoseManager?.reportCGMSensorObservation(self.currentSensorObservation())

            self.publishCGMStatus()
        }
    }

    func cgmManager(_: LoopKit.CGMManager, hasNew events: [LoopKit.PersistedCgmEvent]) {
        processQueue.async { [weak self] in
            guard let self = self else { return }

            dispatchPrecondition(condition: .onQueue(self.processQueue))

            // TODO: Events in APS ?
            // currently only display in log the date of the event
            events.forEach { event in
                debug(.cgm, "CGM event \(event.type) at \(event.date)")

                if event.type == .sensorStart {
                    info(.cgm, "Sensor started")
                    self.glucoseManager?.removeCalibrations()
                    self.glucoseManager?.startCGMSensorSession(startedAt: event.date)
                    // A new sensor resets the UKF's learned noise, as AAPS does on a sensor change
                    BaseFetchGlucoseManager.notifySensorChange()
                }
            }
        }
    }

    func startDateToFilterNewData(for _: CGMManager) -> Date? {
        dispatchPrecondition(condition: .onQueue(processQueue))

        return glucoseStorage.lastGlucoseDate()
    }

    func cgmManagerDidUpdateState(_ cgmManager: CGMManager) {
        processQueue.async { [weak self] in
            guard let self = self else { return }

            dispatchPrecondition(condition: .onQueue(self.processQueue))

            self.syncSensorSwitch()

            guard let fetchGlucoseManager = self.glucoseManager else {
                debug(.cgm, "CGM state update ignored: no glucose manager")
                return
            }
            // Adjust app-specific NS Upload setting value when CGM setting is changed
            fetchGlucoseManager.settingsManager.settings.uploadGlucose = cgmManager.shouldSyncToRemoteService

            fetchGlucoseManager.updateGlucoseSource(
                cgmGlucoseSourceType: fetchGlucoseManager.settingsManager.settings.cgm,
                cgmGlucosePluginId: fetchGlucoseManager.settingsManager.settings.cgmPluginIdentifier,
                newManager: cgmManager as? CGMManagerUI
            )

            self.publishCGMStatus()
        }
    }

    func credentialStoragePrefix(for _: CGMManager) -> String {
        // return string unique to this instance of the CGMManager
        UUID().uuidString
    }

    func cgmManager(_: CGMManager, didUpdate status: CGMManagerStatus) {
        debug(.cgm, "CGM status: valid sensor session \(status.hasValidSensorSession)")
        processQueue.async { [weak self] in
            guard let self = self else { return }

            dispatchPrecondition(condition: .onQueue(self.processQueue))

            if self.cgmHasValidSensorSession != status.hasValidSensorSession {
                info(.cgm, status.hasValidSensorSession ? "Sensor session started" : "Sensor session ended")
                self.cgmHasValidSensorSession = status.hasValidSensorSession
            }
        }
    }

    // The live reading carries the sensor state; a backfill's .newData says nothing about it.
    private func currentSensorObservation() -> CGMSensorObservation {
        if let cgmTransmitterManager = cgmManager as? G7CGMManager {
            return cgmTransmitterManager.latestReading?.algorithmState.observation ?? .unavailable
        } else if let cgmTransmitterManager = cgmManager as? G6SensorKit.G6CGMManager {
            return cgmTransmitterManager.state.algorithmStateRawValue.map {
                CalibrationState(rawValue: $0).observation
            } ?? .unavailable
        }
        return .unavailable
    }

    /// Converts a plugin reading result to Trio's glucose values. Also used by `DexcomShareFallback`.
    func readCGMResult(readingResult: CGMReadingResult) -> Result<[BloodGlucose], Error> {
        if glucoseManager?.glucoseSource == nil {
            debug(.cgm, "CGM reading received with no glucose source set")
        }

        switch readingResult {
        case let .newData(allValues):
            // A reading dated in the future would become the newest stored reading, and every real
            // reading after it would count as history: no new loops, and the future one shown as
            // current. Readings dated more than a day ago are never real backfill either, and would
            // still be stored and uploaded to Nightscout. Both are garbage (seen from G6SensorKit
            // backfill, dated decades away), so they are dropped here, for every CGM.
            let now = Date()
            let latestAllowed = now.addingTimeInterval(Self.futureReadingTolerance)
            let earliestAllowed = now.addingTimeInterval(-Self.oldestReadingAge)
            let isPlausible: (NewGlucoseSample) -> Bool = { $0.date <= latestAllowed && $0.date >= earliestAllowed }
            let values = allValues.filter(isPlausible)
            if values.count < allValues.count {
                let dropped = allValues.filter { !isPlausible($0) }
                let description = dropped.map {
                    "\(Int($0.quantity.doubleValue(for: .milligramsPerDeciliter))) mg/dL at \($0.date)"
                }.joined(separator: ", ")
                warning(.cgm, "Dropped \(dropped.count) CGM readings with impossible dates: \(description)")
                if let cgmManager = cgmManager {
                    deviceLogStore.log(
                        managerIdentifier: cgmManager.pluginIdentifier,
                        deviceIdentifier: nil,
                        type: .error,
                        message: "Dropped \(dropped.count) readings with impossible dates: \(description)"
                    )
                }
            }

            var sensorActivatedAt: Date?
            var sensorStartDate: Date?
            var sensorTransmitterID: String?

            /// SAGE
            if let cgmTransmitterManager = cgmManager as? LibreTransmitterManagerV3 {
                let sensorInfo = cgmTransmitterManager.sensorInfoObservable
                sensorActivatedAt = sensorInfo.activatedAt
                sensorStartDate = sensorInfo.activatedAt
                sensorTransmitterID = sensorInfo.sensorSerial
            } else if let cgmTransmitterManager = cgmManager as? G6SensorKit.G6CGMManager {
                sensorActivatedAt = cgmTransmitterManager.state.transmitterStartDate
                sensorStartDate = cgmTransmitterManager.state.sensorStartDate
                sensorTransmitterID = cgmTransmitterManager.state.transmitterID
            } else if let cgmTransmitterManager = cgmManager as? G7CGMManager {
                sensorActivatedAt = cgmTransmitterManager.sensorActivatedAt
                sensorStartDate = cgmTransmitterManager.sensorActivatedAt
                sensorTransmitterID = cgmTransmitterManager.sensorName
            } else if let cgmTransmitterManager = cgmManager as? LibreLoopCGMManager {
                sensorActivatedAt = cgmTransmitterManager.state.activatedAt
                sensorStartDate = cgmTransmitterManager.state.activatedAt
                sensorTransmitterID = cgmTransmitterManager.state.sensorSerial
            } else if let cgmTransmitterManager = cgmManager as? AccuChekCgmManager {
                sensorActivatedAt = cgmTransmitterManager.state.cgmStartTime
                sensorStartDate = cgmTransmitterManager.state.cgmStartTime
                sensorTransmitterID = cgmTransmitterManager.state.sensorInfo?.serialNumber
            } else if let cgmTransmitterManager = cgmManager as? EversenseCGMManager {
                sensorActivatedAt = cgmTransmitterManager.state.activatedAt
                sensorStartDate = cgmTransmitterManager.state.activatedAt
                sensorTransmitterID = cgmTransmitterManager.state.bleNameString
            } else if let cgmTransmitterManager = cgmManager as? SyaiCGMManager {
                sensorActivatedAt = cgmTransmitterManager.state.activatedAt
                sensorStartDate = cgmTransmitterManager.state.activatedAt
                sensorTransmitterID = cgmTransmitterManager.state.mac
            }

            // isDisplayOnly means "shifted for visual consistency after calibration"
            // (LoopKit), not "unsafe to dose"; drivers withhold sensor-reported faults.
            let bloodGlucose = values.compactMap { newGlucoseSample -> BloodGlucose? in
                if newGlucoseSample.isDisplayOnly {
                    debug(.cgm, "Display-only reading at \(newGlucoseSample.date), storing it")
                }

                let quantity = newGlucoseSample.quantity

                let value = Int(quantity.doubleValue(for: .milligramsPerDeciliter))

                if newGlucoseSample.wasUserEntered {
                    // Store the calibration for the sensor as manual glucose
                    return BloodGlucose(
                        id: UUID().uuidString,
                        mbg: value,
                        date: Decimal(Int(newGlucoseSample.date.timeIntervalSince1970 * 1000)),
                        dateString: newGlucoseSample.date,
                        filtered: nil,
                        noise: nil,
                        glucose: value,
                        type: "mbg",
                        activationDate: sensorActivatedAt,
                        sessionStartDate: sensorStartDate,
                        transmitterID: sensorTransmitterID
                    )
                }

                return BloodGlucose(
                    id: UUID().uuidString,
                    sgv: value,
                    direction: .init(trendType: newGlucoseSample.trend),
                    date: Decimal(Int(newGlucoseSample.date.timeIntervalSince1970 * 1000)),
                    dateString: newGlucoseSample.date,
                    unfiltered: Decimal(value),
                    filtered: nil,
                    noise: nil,
                    glucose: value,
                    type: "sgv",
                    activationDate: sensorActivatedAt,
                    sessionStartDate: sensorStartDate,
                    transmitterID: sensorTransmitterID
                )
            }
            return .success(bloodGlucose)
        case .unreliableData:
            // loopManager.receivedUnreliableCGMReading()
            return .failure(GlucoseDataError.unreliableData)
        case .noData:
            return .failure(GlucoseDataError.noData)
        case let .error(error):
            return .failure(error)
        }
    }
}

extension PluginSource {
    func sourceInfo() -> [String: Any]? {
        [GlucoseSourceKey.description.rawValue: "Plugin CGM source"]
    }
}
