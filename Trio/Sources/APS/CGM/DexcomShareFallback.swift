import Foundation
import G6SensorCore
import G6SensorKit
import LoopKit
import ShareClient
import UIKit

/// Recovers Dexcom G6 readings that Bluetooth missed, from Dexcom Share.
///
/// In passive mode, G6SensorKit reads the transmitter alongside the Dexcom app, which also
/// uploads every reading to Dexcom Share. When Bluetooth misses a reading, Share usually has it
/// within 15 seconds. G6SensorKit has no Share client, so this class talks to Share itself, with
/// the login saved in the keychain by the earlier G6 plugin (CGMBLEKit) or by Trio's Dexcom Share
/// CGM option. It does two things:
///
/// 1. **Fills gaps.** On Trio's fetch timer, if the newest stored reading is more than 4.5 minutes
///    old, it fetches the last 30 minutes from Share. CGMBLEKit did this itself.
/// 2. **Asks Share right after a missed reading.** When a passive connection ends without a
///    reading (`PassiveTransmitterSession.connectionDidEndNotification`), it asks Share 5, 12 and
///    20 seconds later, instead of waiting 5 minutes for the next connection.
///
/// Readings are stored through `FetchGlucoseManager.newGlucoseFromCgmManager`, the same path
/// Bluetooth readings take, so the usual protections apply: a reading only counts as new if it is
/// more than 3.5 minutes after the last stored one, and loops never start within 3 minutes of each
/// other. On top of that, Share readings dated more than a minute in the future are ignored, and
/// if the next Bluetooth reading is under 3.5 minutes away, Share readings are stored as history
/// only, so they never cause an extra loop.
///
/// Only runs for G6SensorKit in passive mode with a saved Share login. Every step is written to
/// the CGM log (tagged `[G6DIAG]`), so log exports show what happened.
///
/// Runs on the `PluginSource` process queue.
final class DexcomShareFallback {
    /// G6 readings arrive every 5 minutes.
    private static let readingInterval: TimeInterval = 5 * 60

    /// Fill gaps when the newest stored reading is older than this, as CGMBLEKit did.
    private static let staleAfter: TimeInterval = 4.5 * 60

    /// Gap filling asks Share at most this often.
    private static let minimumFetchSpacing: TimeInterval = 60

    /// How many readings to ask Share for: 30 minutes.
    private static let readingsPerFetch = 6

    /// When to ask Share after a connection ends without a reading, in seconds. Kept well inside
    /// the 30 seconds or so of background time iOS allows.
    private static let retryDelays: [TimeInterval] = [5, 12, 20]

    /// A retry that runs this much later than scheduled means iOS suspended the app in between.
    private static let retryLateTolerance: TimeInterval = 10

    /// A connection this soon after the last Bluetooth reading is the short follow-up connection
    /// after a good reading, not a missed one.
    private static let followUpConnectionWindow: TimeInterval = 270

    /// Share readings dated further ahead of the phone's clock than this are ignored. A reading
    /// from the future would make Trio reject real readings until the clock caught up.
    private static let futureTolerance: TimeInterval = 60

    /// How long to keep background time after storing a recovered reading, so glucose storage and
    /// the loop can take over theirs.
    private static let holdAfterStore: TimeInterval = 5

    /// The keychain label ShareClient saves the Dexcom Share login under.
    private static let shareCredentialsLabel = "DexcomShare2"

    private weak var source: PluginSource?
    private let processQueue: DispatchQueue
    private let glucoseStorage: GlucoseStorage
    private let deviceLogStore: DeviceLogStore

    // Only touched on `processQueue`
    private var retryRunning = false
    private var fetchRunning = false
    private var lastFetchStarted: Date?
    /// The reading the last retry looked for, so a burst of empty connections in one 5-minute
    /// cycle asks Share once, not once per connection.
    private var lastRetriedReading: Date?
    private var shareClient: ShareClient?
    private var shareClientKey: String?
    private var loggedMissingLogin = false
    private var connectionObserver: NSObjectProtocol?

    init(source: PluginSource, processQueue: DispatchQueue, glucoseStorage: GlucoseStorage, deviceLogStore: DeviceLogStore) {
        self.source = source
        self.processQueue = processQueue
        self.glucoseStorage = glucoseStorage
        self.deviceLogStore = deviceLogStore

        connectionObserver = Foundation.NotificationCenter.default.addObserver(
            forName: PassiveTransmitterSession.connectionDidEndNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let session = userInfo?[PassiveTransmitterSession.connectionDidEndSessionKey] as? String ?? "C?"
            let receivedGlucose = userInfo?[PassiveTransmitterSession.connectionDidEndReceivedGlucoseKey] as? Bool ?? true
            guard let self = self else { return }
            self.processQueue.async {
                self.connectionDidEnd(session: session, receivedGlucose: receivedGlucose)
            }
        }
    }

    deinit {
        if let observer = connectionObserver {
            Foundation.NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - When this applies

    /// The G6 manager, if it runs in passive mode (alongside the Dexcom app, which uploads to Share).
    private var passiveG6Manager: G6SensorKit.G6CGMManager? {
        guard let manager = source?.cgmManager as? G6SensorKit.G6CGMManager,
              manager.state.passiveModeEnabled
        else {
            return nil
        }
        return manager
    }

    /// The Share client for the saved login, or nil when there is none. Kept while the login is
    /// unchanged, so its session token is reused.
    private func currentShareClient() -> ShareClient? {
        let keychain = KeychainManager()
        let credentials = (try? keychain.getInternetCredentials(label: Self.shareCredentialsLabel))
            ?? URL(string: KnownShareServers.US.rawValue).flatMap { try? keychain.getInternetCredentials(url: $0) }

        guard let credentials = credentials else {
            if !loggedMissingLogin {
                loggedMissingLogin = true
                log("share: no Dexcom Share login saved; Share fallback is off")
            }
            shareClient = nil
            shareClientKey = nil
            return nil
        }
        loggedMissingLogin = false

        let key = "\(credentials.username)|\(credentials.url.absoluteString)"
        if key != shareClientKey || shareClient == nil {
            shareClient = ShareClient(
                username: credentials.username,
                password: credentials.password,
                shareServer: credentials.url.absoluteString
            )
            shareClientKey = key
        }
        return shareClient
    }

    // MARK: - Filling gaps on the fetch timer

    /// Called on each tick of Trio's CGM fetch timer. Asks Share when the newest stored reading is
    /// more than 4.5 minutes old.
    func fetchIfStale() {
        processQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.passiveG6Manager != nil, !self.fetchRunning, !self.retryRunning else { return }

            let lastStored = self.glucoseStorage.syncDate()
            guard Date().timeIntervalSince(lastStored) > Self.staleAfter else { return }
            if let last = self.lastFetchStarted, Date().timeIntervalSince(last) < Self.minimumFetchSpacing { return }
            guard let client = self.currentShareClient() else { return }

            self.fetchRunning = true
            self.lastFetchStarted = Date()

            let backgroundTask = SelfEndingBackgroundTask(name: "Fetch Dexcom Share readings") { [weak self] in
                self?.processQueue.async {
                    self?.log("share fetch: iOS background time expired")
                }
            }

            self.fetchFromShare(client) { [weak self] result in
                guard let self = self else {
                    backgroundTask.end()
                    return
                }
                defer {
                    self.fetchRunning = false
                    backgroundTask.end()
                }

                switch result {
                case let .success(samples):
                    guard !samples.isEmpty else { return }
                    let newest = samples.map(\.date).max() ?? Date.distantPast
                    self.log("share fetch returned \(samples.count) readings up to \(newest); last stored \(lastStored)")
                    self.store(samples)
                case let .failure(error):
                    self.log("share fetch failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Asking Share right after a missed reading

    /// Called when a passive G6 connection ends. Starts a retry if the connection should have
    /// delivered a reading and didn't.
    ///
    /// Must run on `processQueue`.
    private func connectionDidEnd(session: String, receivedGlucose: Bool) {
        dispatchPrecondition(condition: .onQueue(processQueue))

        guard !receivedGlucose, !retryRunning, let manager = passiveG6Manager else { return }

        // The short follow-up connection after a good reading is not a miss
        let lastReading = manager.state.latestReading?.date
        if let lastReading = lastReading, Date().timeIntervalSince(lastReading) < Self.followUpConnectionWindow {
            return
        }

        // Once per missed reading: the reading that should have arrived in this 5-minute cycle
        let missedReading = lastReading.map { last -> Date in
            let cycles = max(1, Int((Date().timeIntervalSince(last) + 30) / Self.readingInterval))
            return last.addingTimeInterval(Double(cycles) * Self.readingInterval)
        }
        if let missedReading = missedReading, missedReading == lastRetriedReading {
            return
        }

        guard let client = currentShareClient() else { return }

        lastRetriedReading = missedReading
        retryRunning = true
        let endedAt = Date()
        let lastReadingText = lastReading.map { "\($0)" } ?? "none"
        let missedReadingText = missedReading.map { "\($0)" } ?? "unknown"
        log(
            "share retry \(session): connection ended without a reading; last Bluetooth reading \(lastReadingText), missed reading due \(missedReadingText)"
        )

        let backgroundTask = SelfEndingBackgroundTask(name: "Check Dexcom Share after a missed reading") { [weak self] in
            self?.processQueue.async {
                self?.log("share retry \(session): iOS background time expired")
            }
        }
        logAppState(prefix: "share retry \(session) start")

        retry(attempt: 0, client: client, session: session, endedAt: endedAt, missedReading: missedReading) { [weak self] in
            backgroundTask.end()
            self?.retryRunning = false
        }
    }

    /// True when a reading dated `date` is the missed reading or a newer one. Readings land within
    /// a few seconds of their 5-minute slot, so anything past the midpoint before the slot counts.
    ///
    /// Compared against the missed reading, not the last Bluetooth reading: after two misses in a
    /// row, the first one may already have come from Share, and it must not end the search for the
    /// second.
    private static func reaches(_ date: Date, missedReading: Date) -> Bool {
        date > missedReading.addingTimeInterval(-readingInterval / 2)
    }

    /// One attempt, then the next, until Share has the reading or the attempts run out.
    /// `missedReading` is nil when there has been no Bluetooth reading yet; then any Share reading
    /// counts.
    ///
    /// Must run on `processQueue`. `done` is called on `processQueue`.
    private func retry(
        attempt: Int,
        client: ShareClient,
        session: String,
        endedAt: Date,
        missedReading: Date?,
        done: @escaping () -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(processQueue))

        guard attempt < Self.retryDelays.count else {
            let lastDelay = Int(Self.retryDelays.last ?? 0)
            log("share retry \(session): Share did not have a newer reading by +\(lastDelay) s")
            done()
            return
        }

        let delay = Self.retryDelays[attempt]
        let prefix = "share retry \(session) +\(Int(delay)) s"
        let scheduledAt = endedAt.addingTimeInterval(delay)

        processQueue.asyncAfter(deadline: .now() + max(0, scheduledAt.timeIntervalSinceNow)) { [weak self] in
            guard let self = self else {
                done()
                return
            }

            let lateBy = Date().timeIntervalSince(scheduledAt)
            if lateBy > Self.retryLateTolerance {
                self.log("\(prefix): ran \(Int(lateBy)) s late (Trio was suspended); stopping")
                done()
                return
            }

            // Gap filling on the fetch timer may have stored the reading first
            let lastStored = self.glucoseStorage.syncDate()
            if let missedReading = missedReading, Self.reaches(lastStored, missedReading: missedReading) {
                self.log("\(prefix): missed reading already stored (\(lastStored)); stopping")
                done()
                return
            }

            self.logAppState(prefix: prefix)
            let askedAt = Date()

            self.fetchFromShare(client) { [weak self] result in
                guard let self = self else {
                    done()
                    return
                }

                let roundTrip = String(format: "%.1f", Date().timeIntervalSince(askedAt))
                var found: [NewGlucoseSample]?

                switch result {
                case let .failure(error):
                    self.log("\(prefix): Share fetch failed (\(roundTrip) s): \(error.localizedDescription)")
                case let .success(samples):
                    if let newest = samples.map(\.date).max() {
                        if let missedReading = missedReading, !Self.reaches(newest, missedReading: missedReading) {
                            self.log(
                                "\(prefix): Share newest is \(newest), older than the missed reading due \(missedReading) (\(roundTrip) s)"
                            )
                        } else {
                            let afterReading = Int(Date().timeIntervalSince(newest))
                            let afterConnectionEnd = Int(Date().timeIntervalSince(endedAt))
                            self.log(
                                "\(prefix): Share HAS the missed reading \(newest), \(afterReading) s after its timestamp, \(afterConnectionEnd) s after the connection ended (\(roundTrip) s); storing it"
                            )
                            found = samples
                        }
                    } else {
                        self.log("\(prefix): Share returned no readings (\(roundTrip) s)")
                    }
                }

                if let found = found {
                    self.store(found)
                    self.processQueue.asyncAfter(deadline: .now() + Self.holdAfterStore) {
                        done()
                    }
                } else {
                    self.retry(
                        attempt: attempt + 1,
                        client: client,
                        session: session,
                        endedAt: endedAt,
                        missedReading: missedReading,
                        done: done
                    )
                }
            }
        }
    }

    // MARK: - Talking to Share

    /// Fetches the last 30 minutes from Share as glucose samples, oldest first, leaving out
    /// readings Share marks as invalid and readings dated in the future. `completion` is called on
    /// `processQueue`.
    private func fetchFromShare(_ client: ShareClient, completion: @escaping (Result<[NewGlucoseSample], Error>) -> Void) {
        client.fetchLast(Self.readingsPerFetch) { [weak self] error, glucose in
            guard let self = self else { return }
            self.processQueue.async {
                if let error = error {
                    completion(.failure(error))
                    return
                }

                let latestAllowed = Date().addingTimeInterval(Self.futureTolerance)
                let all = (glucose ?? []).filter(\.isStateValid).sorted { $0.startDate < $1.startDate }
                let futureCount = all.filter { $0.startDate > latestAllowed }.count
                if futureCount > 0 {
                    self.log("share ignoring \(futureCount) readings dated more than \(Int(Self.futureTolerance)) s in the future")
                }

                let samples = all.filter { $0.startDate <= latestAllowed }.map {
                    NewGlucoseSample(
                        date: $0.startDate,
                        quantity: $0.quantity,
                        condition: $0.condition,
                        trend: $0.trendType,
                        trendRate: $0.trendRate,
                        isDisplayOnly: false,
                        wasUserEntered: false,
                        syncIdentifier: "\(Int($0.startDate.timeIntervalSince1970))"
                    )
                }
                completion(.success(samples))
            }
        }
    }

    // MARK: - Storing

    /// Stores Share readings. Newer readings count as new (and trigger a loop) unless the next
    /// Bluetooth reading is close; older ones are backfill. Storage drops duplicates.
    ///
    /// Must run on `processQueue`.
    private func store(_ samples: [NewGlucoseSample]) {
        dispatchPrecondition(condition: .onQueue(processQueue))

        guard let source = source else { return }

        let glucose: [BloodGlucose]
        switch source.readCGMResult(readingResult: .newData(samples)) {
        case let .success(values):
            glucose = values
        case let .failure(error):
            log("share readings not usable: \(error.localizedDescription)")
            return
        }

        guard glucose.isNotEmpty else { return }

        let lastStored = glucoseStorage.syncDate()
        let newerCount = glucose.filter { $0.dateString > lastStored }.count

        // A loop now would make the next Bluetooth reading's loop be skipped as too soon. The 30 s
        // of slack covers the pump update that runs before a triggered loop starts.
        if newerCount > 0, let nextBluetoothReading = expectedNextBluetoothReading(),
           nextBluetoothReading.timeIntervalSinceNow < Config.loopInterval + 30
        {
            log(
                "share storing \(glucose.count) readings as history only (\(newerCount) newer than last stored \(lastStored)); next Bluetooth reading due \(nextBluetoothReading)"
            )
            Task {
                do {
                    try await self.glucoseStorage.backfillGlucose(glucose)
                } catch {
                    warning(.cgm, "Storing Dexcom Share history failed", error: error)
                }
            }
            return
        }

        log(
            "share storing \(glucose.count) readings (\(newerCount) newer than last stored \(lastStored), rest backfill or duplicate)"
        )
        source.glucoseManager?.newGlucoseFromCgmManager(newGlucose: glucose)
    }

    /// When the next Bluetooth reading should arrive: 5-minute steps from the last one, plus
    /// 10 seconds for the connection (readings arrive 6 to 12 seconds after their timestamp).
    /// Nil if there's no Bluetooth reading yet.
    private func expectedNextBluetoothReading() -> Date? {
        guard let last = passiveG6Manager?.state.latestReading?.date else { return nil }

        let elapsed = max(0, Date().timeIntervalSince(last))
        let intervalsElapsed = (elapsed / Self.readingInterval).rounded(.down) + 1
        return last.addingTimeInterval(intervalsElapsed * Self.readingInterval + 10)
    }

    // MARK: - Logging

    /// Logs app state, lock state and remaining background time. UIKit, so read on the main queue.
    private func logAppState(prefix: String) {
        DispatchQueue.main.async { [weak self] in
            let app = UIApplication.shared
            let state: String
            switch app.applicationState {
            case .active: state = "active"
            case .inactive: state = "inactive"
            case .background: state = "background"
            @unknown default: state = "unknown"
            }
            let remaining = app.backgroundTimeRemaining
            let remainingText = remaining > 1_000_000 ? "unlimited" : String(format: "%.0f s", remaining)
            let lockText = app.isProtectedDataAvailable ? "unlocked" : "locked"
            self?.processQueue.async {
                self?.log("\(prefix): app \(state), phone \(lockText), background time left \(remainingText)")
            }
        }
    }

    /// Writes a line to the CGM's device log, so it appears in the CGM log export.
    private func log(_ message: String) {
        guard let pluginIdentifier = source?.cgmManager?.pluginIdentifier else { return }
        deviceLogStore.log(
            managerIdentifier: pluginIdentifier,
            deviceIdentifier: nil,
            type: .delegate,
            message: "[G6DIAG] " + message
        )
    }
}

/// Background time that ends itself when iOS reclaims it. Trio's `startBackgroundTask` helper
/// doesn't end the task on expiry, and an app that holds expired background time can be
/// terminated.
private final class SelfEndingBackgroundTask {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    init(name: String, onExpire: @escaping () -> Void) {
        let newID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpire()
            self?.end()
        }
        lock.lock()
        taskID = newID
        lock.unlock()
    }

    func end() {
        lock.lock()
        let id = taskID
        taskID = .invalid
        lock.unlock()

        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}
