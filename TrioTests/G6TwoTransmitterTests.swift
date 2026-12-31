import Foundation
import G6SensorCore
import G6SensorKit
import LoopKit
import Testing

// Two G6 transmitters read at once: the one Trio loops from, and a second one, the next sensor while
// it is prepared or the last one while it still runs. The host holds one manager; the second
// transmitter is that manager's standby. The simulator's stand-in session first touches state ~5 s
// after init; every test finishes before that.

private typealias PairedG6Manager = G6SensorKit.G6CGMManager

private enum G6Pair {
    static let first = "8AAAA1"
    static let second = "8BBBB2"

    static func reading(at date: Date, mgdL: Double = 120, displayOnly: Bool = false) -> G6StoredReading {
        G6StoredReading(
            date: date,
            glucoseMgDL: mgdL,
            trendRateMgDLPerMinute: 0.5,
            isDisplayOnly: displayOnly,
            syncIdentifier: "synthetic-\(Int(date.timeIntervalSince1970))-\(Int(mgdL))",
            calibrationStateRawValue: 6
        )
    }

    /// A transmitter with a session past warm-up and these readings, oldest first.
    static func running(
        _ transmitterID: String,
        readings: [G6StoredReading],
        _ configure: (inout G6CGMManagerState) -> Void = { _ in }
    ) -> G6CGMManagerState {
        var state = G6CGMManagerState(
            transmitterID: transmitterID,
            transmitterStartDate: Date().addingTimeInterval(-20 * 24 * 60 * 60),
            sensorStartDate: Date().addingTimeInterval(-2 * 24 * 60 * 60),
            sensorCode: "5915",
            passiveModeEnabled: false,
            transmitterExpiryInDays: 180,
            latestReading: readings.last,
            recentReadings: readings,
            isOnboarded: true,
            algorithmStateRawValue: 6,
            algorithmStateDate: Date()
        )
        configure(&state)
        return state
    }

    /// The host's manager reading `first`, with `second` as its standby, both with current readings.
    static func pair(
        firstReadings: [G6StoredReading]? = nil,
        secondReadings: [G6StoredReading]? = nil,
        _ configure: (inout G6CGMManagerState) -> Void = { _ in }
    ) throws -> PairedG6Manager {
        let now = Date()
        var raw = running(first, readings: firstReadings ?? [reading(at: now.addingTimeInterval(-60))], configure).rawValue
        raw["standby"] = running(second, readings: secondReadings ?? [reading(at: now.addingTimeInterval(-50), mgdL: 150)]).rawValue
        return try #require(PairedG6Manager(rawState: raw))
    }
}

/// What the host is told, in order.
private final class G6HostSpy {
    enum Heard: Equatable {
        case stateChanged(transmitterID: String)
        case readings([Double])
        case sensorStarted(transmitterID: String?)
        case otherEvent
    }

    private let lock = NSLock()
    private var items: [Heard] = []

    fileprivate var heard: [Heard] {
        get { lock.lock(); defer { lock.unlock() }; return items }
        set { lock.lock(); defer { lock.unlock() }; items = newValue }
    }

    fileprivate func note(_ item: Heard) {
        lock.lock()
        defer { lock.unlock() }
        items.append(item)
    }

    func attach(to manager: PairedG6Manager) {
        manager.cgmManagerDelegate = self
    }

    /// Everything queued for the host has arrived when this returns: the manager delivers its calls on tasks,
    /// one after the other, and nothing more has come for a moment.
    func settled() -> [Heard] {
        var last = -1
        var quiet = 0
        for _ in 0 ..< 200 {
            let count = heard.count
            quiet = count == last ? quiet + 1 : 0
            last = count
            if quiet >= 6 { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return heard
    }

    func reset() {
        _ = settled()
        heard = []
    }
}

// The conformance is in an extension, as Trio's own is: declared on the class, the alert store's
// main-actor requirements would put the whole class on the main actor.
extension G6HostSpy: CGMManagerDelegate {
    func startDateToFilterNewData(for _: CGMManager) -> Date? { nil }

    func cgmManager(_: CGMManager, hasNew readingResult: CGMReadingResult) {
        if case let .newData(samples) = readingResult {
            note(.readings(samples.map { $0.quantity.doubleValue(for: .milligramsPerDeciliter) }))
        }
    }

    func cgmManager(_: CGMManager, hasNew events: [PersistedCgmEvent]) {
        for event in events {
            note(event.type == .sensorStart ? .sensorStarted(transmitterID: event.deviceIdentifier) : .otherEvent)
        }
    }

    func cgmManagerWantsDeletion(_: CGMManager) async {}

    func cgmManagerDidUpdateState(_ manager: CGMManager) {
        let transmitterID = (manager.rawState["transmitterID"] as? String) ?? ""
        note(.stateChanged(transmitterID: transmitterID))
    }

    func credentialStoragePrefix(for _: CGMManager) -> String { "spy" }

    func cgmManager(_: CGMManager, didUpdate _: CGMManagerStatus) {}

    func deviceManager(
        _: DeviceManager,
        logEventForDeviceIdentifier _: String?,
        type _: DeviceLogEntryType,
        message _: String,
        completion: ((Error?) -> Void)?
    ) {
        completion?(nil)
    }

    func deviceManagerControlDidBecomeReady(_: DeviceManager) {}

    nonisolated func issueAlert(_: LoopKit.Alert) async {}

    nonisolated func retractAlert(identifier _: LoopKit.Alert.Identifier) async {}

    nonisolated func doesIssuedAlertExist(identifier _: LoopKit.Alert.Identifier) async throws -> Bool { false }

    nonisolated func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }

    nonisolated func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }

    nonisolated func recordRetractedAlert(_: LoopKit.Alert, at _: Date) async throws {}
}

// MARK: - The second transmitter

@Suite("G6SensorKit: second transmitter") struct G6StandbyTests {
    @Test("A second transmitter is read on the other Bluetooth connection and saved with the first") func addAndRestore() throws {
        let manager = PairedG6Manager(state: G6Pair.running(G6Pair.first, readings: []))
        #expect(manager.standby == nil)
        #expect(manager.canHaveStandby)

        let standby = try #require(manager.addStandby(transmitterID: G6Pair.second))
        #expect(manager.standby === standby)
        #expect(standby.isStandby)
        #expect(!manager.isStandby)
        #expect(standby.state.transmitterID == G6Pair.second)
        #expect(!standby.state.passiveModeEnabled)
        #expect(manager.state.radio == 0)
        #expect(standby.state.radio == 1)
        #expect(manager.state.restoreIdentifier != standby.state.restoreIdentifier)

        // Asking again gives the one that is there.
        #expect(manager.addStandby(transmitterID: "8CCCC3") === standby)

        let saved = manager.rawState
        #expect((saved["standby"] as? [String: Any])?["transmitterID"] as? String == G6Pair.second)

        let restored = try #require(PairedG6Manager(rawState: saved))
        #expect(restored.state.transmitterID == G6Pair.first)
        #expect(restored.standby?.state.transmitterID == G6Pair.second)
        #expect(restored.standby?.state.radio == 1)
    }

    @Test("Removing the second transmitter takes it out of the saved state") func remove() throws {
        let manager = try G6Pair.pair()
        #expect(manager.standby != nil)
        manager.removeStandby()
        #expect(manager.standby == nil)
        #expect(manager.rawState["standby"] == nil)
        #expect(manager.state.transmitterID == G6Pair.first)
    }

    @Test("No second transmitter in passive mode, for the same transmitter, or on a standby") func whereThereIsNone() throws {
        let passive = PairedG6Manager(state: G6Pair.running(G6Pair.first, readings: []) { $0.passiveModeEnabled = true })
        #expect(!passive.canHaveStandby)
        #expect(passive.addStandby(transmitterID: G6Pair.second) == nil)

        let direct = PairedG6Manager(state: G6Pair.running(G6Pair.first, readings: []))
        #expect(direct.addStandby(transmitterID: G6Pair.first) == nil)
        #expect(direct.standby == nil)

        let standby = try #require(direct.addStandby(transmitterID: G6Pair.second))
        #expect(!standby.canHaveStandby)
        #expect(standby.addStandby(transmitterID: "8CCCC3") == nil)
    }

    @Test("Passive mode is refused while a second transmitter is read") func noPassiveWithStandby() throws {
        let manager = try G6Pair.pair()
        manager.setPassiveModeEnabled(true)
        #expect(!manager.state.passiveModeEnabled)

        manager.removeStandby()
        manager.setPassiveModeEnabled(true)
        #expect(manager.state.passiveModeEnabled)
    }

    @Test("A saved second transmitter is dropped when the first is in passive mode") func passiveDropsSavedStandby() throws {
        var raw = G6Pair.running(G6Pair.first, readings: []) { $0.passiveModeEnabled = true }.rawValue
        raw["standby"] = G6Pair.running(G6Pair.second, readings: []).rawValue
        let manager = try #require(PairedG6Manager(rawState: raw))
        #expect(manager.standby == nil)
    }

    @Test("The watch is told about the transmitter the phone loops from only") func watchExport() throws {
        let manager = try G6Pair.pair { $0.watchDirectReadEnabled = true }
        let exported = manager.exportConfiguration().state
        #expect(exported["transmitterID"] as? String == G6Pair.first)
        #expect(exported["standby"] == nil)
    }

    @Test("Neither transmitter can be replaced by the other") func replaceWithTheOther() throws {
        let manager = try G6Pair.pair()
        manager.replaceTransmitter(id: G6Pair.second)
        #expect(manager.state.transmitterID == G6Pair.first)
        manager.standby?.replaceTransmitter(id: G6Pair.first)
        #expect(manager.standby?.state.transmitterID == G6Pair.second)
    }

    @Test("Replacing the transmitter Trio loops from marks the change of sensor") func replaceMarksTheChange() throws {
        let manager = try G6Pair.pair()
        #expect(manager.state.dosingSince == nil)
        let before = Date()
        manager.replaceTransmitter(id: "8CCCC3")
        #expect(manager.state.transmitterID == "8CCCC3")
        #expect(try #require(manager.state.dosingSince) >= before)

        manager.standby?.replaceTransmitter(id: "8DDDD4")
        #expect(manager.standby?.state.transmitterID == "8DDDD4")
        #expect(manager.standby?.state.dosingSince == nil)
    }
}

// MARK: - Changing which transmitter Trio loops from

@Suite("G6SensorKit: changing transmitters") struct G6SwapTests {
    @Test("Not without a current reading from the other transmitter") func needsACurrentReading() throws {
        let now = Date()

        let stale = try G6Pair.pair(secondReadings: [G6Pair.reading(at: now.addingTimeInterval(-15 * 60))])
        #expect(!stale.standbyIsReadyForDosing)
        #expect(!stale.useStandbyForDosing())
        #expect(stale.state.transmitterID == G6Pair.first)
        #expect(stale.state.dosingSince == nil)

        let none = try G6Pair.pair(secondReadings: [])
        #expect(!none.useStandbyForDosing())

        var raw = G6Pair.running(G6Pair.first, readings: [G6Pair.reading(at: now.addingTimeInterval(-60))]).rawValue
        raw["standby"] = G6Pair.running(G6Pair.second, readings: [G6Pair.reading(at: now.addingTimeInterval(-60))]) {
            // Started ten minutes ago: in warm-up.
            $0.sensorStartDate = now.addingTimeInterval(-10 * 60)
            $0.algorithmStateRawValue = 2
        }.rawValue
        let warmingUp = try #require(PairedG6Manager(rawState: raw))
        #expect(!warmingUp.useStandbyForDosing())

        let alone = PairedG6Manager(state: G6Pair.running(G6Pair.first, readings: []))
        #expect(!alone.useStandbyForDosing())
    }

    @Test("The transmitters change places; what belongs to the place stays") func changesPlaces() throws {
        let now = Date()
        let lastOfFirst = now.addingTimeInterval(-60)
        var raw = G6Pair.running(G6Pair.first, readings: [G6Pair.reading(at: lastOfFirst)]) {
            $0.shouldSyncToRemoteService = false
            $0.watchDirectReadEnabled = true
            $0.shareUsername = "primary-account"
            $0.shareServer = .us
            $0.shareReceiverSerial = "SM11111111"
            $0.shareUploadedThrough = lastOfFirst
            $0.secondaryShareUsername = "secondary-account"
            $0.secondaryShareServer = .us
            $0.secondaryShareReceiverSerial = "SM22222222"
            $0.sensorCode = "9713"
        }.rawValue
        let secondStart = now.addingTimeInterval(-3 * 60 * 60)
        raw["standby"] = G6Pair.running(G6Pair.second, readings: [G6Pair.reading(at: now.addingTimeInterval(-50), mgdL: 150)]) {
            $0.sensorStartDate = secondStart
            $0.radio = 1
        }.rawValue
        let manager = try #require(PairedG6Manager(rawState: raw))
        let standby = try #require(manager.standby)

        // The standby uploads to the secondary account.
        #expect(standby.state.shareUsername == "secondary-account")
        #expect(standby.state.shareReceiverSerial == "SM22222222")
        #expect(standby.state.secondaryShareUsername == nil)

        #expect(manager.standbyIsReadyForDosing)
        #expect(manager.useStandbyForDosing())

        // The same two managers, each with the other's transmitter.
        #expect(manager.standby === standby)
        #expect(manager.state.transmitterID == G6Pair.second)
        #expect(standby.state.transmitterID == G6Pair.first)
        #expect(manager.state.sensorStartDate == secondStart)
        #expect(manager.state.latestReading?.glucoseMgDL == 150)
        #expect(standby.state.latestReading?.glucoseMgDL == 120)
        #expect(standby.state.sensorCode == "9713")

        // The Bluetooth connection stays with its transmitter.
        #expect(manager.state.radio == 1)
        #expect(standby.state.radio == 0)

        // No reading of the new transmitter from before the old one's last is the host's.
        #expect(manager.state.dosingSince == lastOfFirst.addingTimeInterval(1))
        #expect(standby.state.dosingSince == nil)

        // The host's settings and the accounts stay where they were.
        #expect(!manager.state.shouldSyncToRemoteService)
        #expect(manager.state.watchDirectReadEnabled)
        #expect(!standby.state.watchDirectReadEnabled)
        #expect(manager.state.shareUsername == "primary-account")
        #expect(manager.state.shareReceiverSerial == "SM11111111")
        #expect(manager.state.shareUploadedThrough == lastOfFirst)
        #expect(manager.state.secondaryShareUsername == "secondary-account")
        #expect(standby.state.shareUsername == "secondary-account")
        #expect(standby.state.shareReceiverSerial == "SM22222222")
        #expect(standby.state.secondaryShareUsername == nil)

        // And it is saved that way.
        let restored = try #require(PairedG6Manager(rawState: manager.rawState))
        #expect(restored.state.transmitterID == G6Pair.second)
        #expect(restored.state.radio == 1)
        #expect(restored.standby?.state.transmitterID == G6Pair.first)
        #expect(restored.standby?.state.radio == 0)
        #expect(restored.standby?.state.shareUsername == "secondary-account")
    }

    @Test("Queued commands stay with their transmitter") func commandsFollowTheTransmitter() throws {
        // Queued through the saved state: in the simulator, `enqueue` applies a command at once.
        let fingerstick = Date()
        let manager = try G6Pair.pair {
            $0.pendingCommands = [QueuedCommand(.calibrateSensor(toMgDL: 104, at: fingerstick)).rawValue]
        }
        let standby = try #require(manager.standby)
        #expect(manager.state.pendingCommands.count == 1)
        #expect(standby.state.pendingCommands.isEmpty)

        #expect(manager.useStandbyForDosing())

        #expect(manager.state.pendingCommands.isEmpty)
        #expect(standby.state.transmitterID == G6Pair.first)
        #expect(CommandQueue(rawValues: standby.state.pendingCommands).commands == [.calibrateSensor(toMgDL: 104, at: fingerstick)])
    }

    @Test("The host hears of the change, then of the new sensor, then gets its readings since the change")
    func whatTheHostHears() throws {
        let now = Date()
        // The first transmitter was last heard 16 minutes ago. The second has three readings since.
        let lastOfFirst = now.addingTimeInterval(-16 * 60)
        let manager = try G6Pair.pair(
            firstReadings: [G6Pair.reading(at: lastOfFirst, mgdL: 120)],
            secondReadings: [
                G6Pair.reading(at: now.addingTimeInterval(-21 * 60), mgdL: 141),
                G6Pair.reading(at: now.addingTimeInterval(-11 * 60), mgdL: 152),
                G6Pair.reading(at: now.addingTimeInterval(-6 * 60), mgdL: 158),
                G6Pair.reading(at: now.addingTimeInterval(-60), mgdL: 163)
            ]
        )
        let host = G6HostSpy()
        host.attach(to: manager)
        host.reset()

        #expect(manager.useStandbyForDosing())

        let heard = host.settled()
        #expect(heard.first == .stateChanged(transmitterID: G6Pair.second))
        #expect(heard.contains(.sensorStarted(transmitterID: G6Pair.second)))
        // The reading from before the first transmitter's last one is not passed on.
        #expect(heard.contains(.readings([152, 158, 163])))
        let change = try #require(heard.firstIndex(of: .stateChanged(transmitterID: G6Pair.second)))
        let started = try #require(heard.firstIndex(of: .sensorStarted(transmitterID: G6Pair.second)))
        let readings = try #require(heard.firstIndex(of: .readings([152, 158, 163])))
        #expect(change < started)
        #expect(started < readings)
    }

    @Test("With both transmitters current, nothing older than the change is passed on") func nothingOldIsPassedOn() throws {
        let now = Date()
        let manager = try G6Pair.pair(
            firstReadings: [G6Pair.reading(at: now.addingTimeInterval(-40), mgdL: 120)],
            secondReadings: [
                G6Pair.reading(at: now.addingTimeInterval(-5 * 60 - 45), mgdL: 149),
                G6Pair.reading(at: now.addingTimeInterval(-45), mgdL: 150)
            ]
        )
        let host = G6HostSpy()
        host.attach(to: manager)
        host.reset()

        #expect(manager.useStandbyForDosing())

        let heard = host.settled()
        #expect(!heard.contains { if case .readings = $0 { return true } else { return false } })
    }

    @Test("Either transmitter can take over again") func backAgain() throws {
        let manager = try G6Pair.pair()
        #expect(manager.useStandbyForDosing())
        #expect(manager.state.transmitterID == G6Pair.second)
        let firstChange = try #require(manager.state.dosingSince)

        #expect(manager.standbyIsReadyForDosing)
        #expect(manager.useStandbyForDosing())
        #expect(manager.state.transmitterID == G6Pair.first)
        #expect(manager.standby?.state.transmitterID == G6Pair.second)
        #expect(manager.state.radio == 0)
        #expect(try #require(manager.state.dosingSince) >= firstChange)
        #expect(manager.standby?.state.dosingSince == nil)
    }
    @Test("The transmitter that becomes the second one is set up, whatever was left of the other's setup")
    func secondOneIsSetUpAfterTheChange() throws {
        let now = Date()
        var raw = G6Pair.running(G6Pair.first, readings: [G6Pair.reading(at: now.addingTimeInterval(-60))]).rawValue
        raw["standby"] = G6Pair.running(G6Pair.second, readings: [G6Pair.reading(at: now.addingTimeInterval(-50))]) {
            $0.isOnboarded = false
            $0.setupStep = .warmup
        }.rawValue
        let manager = try #require(PairedG6Manager(rawState: raw))
        #expect(manager.standby?.isOnboarded == false)

        #expect(manager.useStandbyForDosing())
        #expect(manager.isOnboarded)
        #expect(manager.state.setupStep == nil)
        let standby = try #require(manager.standby)
        #expect(standby.state.transmitterID == G6Pair.first)
        #expect(standby.isOnboarded)
        #expect(standby.state.setupStep == nil)
    }

    @Test("A second transmitter that was removed cannot take over") func removedCannotTakeOver() throws {
        let manager = try G6Pair.pair()
        manager.removeStandby()
        #expect(!manager.useStandbyForDosing())
        #expect(manager.state.transmitterID == G6Pair.first)
        #expect(manager.state.dosingSince == nil)
        manager.removeStandby()
        #expect(manager.standby == nil)
    }
}

// MARK: - Reading time

@Suite("G6SensorKit: reading time setting") struct G6ReadingTimeSettingTests {
    @Test("On by default, one setting for both transmitters") func oneSetting() throws {
        let manager = try G6Pair.pair()
        #expect(manager.state.alignsReadingTime)
        #expect(manager.standby?.state.alignsReadingTime == true)

        manager.standby?.setAlignsReadingTime(false)
        #expect(!manager.state.alignsReadingTime)
        #expect(manager.standby?.state.alignsReadingTime == false)

        let restored = try #require(PairedG6Manager(rawState: manager.rawState))
        #expect(!restored.state.alignsReadingTime)
        #expect(restored.standby?.state.alignsReadingTime == false)

        restored.setAlignsReadingTime(true)
        #expect(restored.standby?.state.alignsReadingTime == true)
    }

    @Test("A second transmitter added later takes the setting") func addedLater() throws {
        let manager = PairedG6Manager(state: G6Pair.running(G6Pair.first, readings: []) { $0.alignsReadingTime = false })
        let standby = try #require(manager.addStandby(transmitterID: G6Pair.second))
        #expect(!standby.state.alignsReadingTime)
    }

    @Test("Where the readings fall follows from when the transmitter's clock started") func readingPhase() {
        // A clock started 226 s past a five-minute mark reads glucose on the marks.
        let mark = Date(timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 300))
        var state = G6CGMManagerState(transmitterID: G6Pair.first)
        #expect(state.readingPhase == nil)
        state.transmitterStartDate = mark.addingTimeInterval(226.5)
        #expect(abs((state.readingPhase ?? -1) - 0) < 0.001)
        state.transmitterStartDate = mark.addingTimeInterval(240.5)
        #expect(abs((state.readingPhase ?? -1) - 14) < 0.001)
    }

    @Test("The transmitter's mode sets the warm-up and limits the session; the setting is one for both") func mode() throws {
        var state = G6Pair.running(G6Pair.first, readings: []) { $0.sensorLifeDays = 20 }
        #expect(state.transmitterMode == nil)
        #expect(state.modeAtSessionStart == .keep)
        #expect(state.warmupPeriod == G6CGMManagerState.anubisWarmupPeriod)
        #expect(state.sensorLife == 20 * 24 * 3600)

        state.transmitterSensorDays = 10
        state.transmitterWarmupSeconds = 7200
        #expect(state.transmitterMode == .regular)
        #expect(state.warmupPeriod == 7200)
        #expect(state.sensorLife == 10 * 24 * 3600)

        state.transmitterSensorDays = 60
        state.transmitterWarmupSeconds = 3008
        #expect(state.transmitterMode == .extended)
        #expect(state.warmupPeriod == 3008)
        #expect(state.sensorLife == 20 * 24 * 3600)

        state.modeAtSessionStart = .regular
        let restored = try #require(G6CGMManagerState(rawValue: state.rawValue))
        #expect(restored.modeAtSessionStart == .regular)
        #expect(restored.transmitterSensorDays == 60)
        #expect(restored.transmitterWarmupSeconds == 3008)

        #expect(G6ModeAtSessionStart.keep.mode(current: .extended) == .extended)
        #expect(G6ModeAtSessionStart.keep.mode(current: nil) == nil)
        #expect(G6ModeAtSessionStart.extended.mode(current: .regular) == .extended)
        #expect(G6ModeAtSessionStart.regular.mode(current: nil) == .regular)

        let manager = try G6Pair.pair()
        manager.setModeAtSessionStart(.extended)
        #expect(manager.state.modeAtSessionStart == .extended)
        #expect(manager.standby?.state.modeAtSessionStart == .extended)
        #expect(manager.useStandbyForDosing())
        #expect(manager.state.modeAtSessionStart == .extended)
        #expect(manager.standby?.state.modeAtSessionStart == .extended)
    }

    @Test("The session length follows the mode, and the length selected for extended mode is remembered") func sessionLength() throws {
        // Untouched: extended gets the most the mode allows.
        var state = G6Pair.running(G6Pair.first, readings: [])
        #expect(state.sensorLifeDays == 10)
        state.followMode(.extended, days: 60)
        #expect(state.sensorLifeDays == 60)
        #expect(state.extendedSessionDays == 60)

        // A length selected before the mode was ever known was selected for extended mode.
        var earlier = G6Pair.running(G6Pair.first, readings: []) { $0.sensorLifeDays = 20 }
        earlier.followMode(.extended, days: 60)
        #expect(earlier.sensorLifeDays == 20)
        #expect(earlier.extendedSessionDays == 20)
        var tooLong = G6Pair.running(G6Pair.first, readings: []) { $0.sensorLifeDays = 20 }
        tooLong.followMode(.regular, days: 10)
        #expect(tooLong.sensorLifeDays == 10)

        // Selected in extended mode: remembered through regular and back, on both transmitters.
        let manager = try G6Pair.pair()
        manager.setModeAtSessionStart(.extended)
        #expect(manager.state.sensorLifeDays == 60)
        manager.setSensorLifeDays(20)
        #expect(manager.state.extendedSessionDays == 20)
        #expect(manager.standby?.state.extendedSessionDays == 20)

        manager.setSensorLifeDays(15)
        manager.setModeAtSessionStart(.regular)
        #expect(manager.state.sensorLifeDays == 10)
        #expect(manager.standby?.state.sensorLifeDays == 10)
        // A length selected in regular mode is not the one for extended.
        manager.setSensorLifeDays(10)
        #expect(manager.state.extendedSessionDays == 15)

        manager.setModeAtSessionStart(.extended)
        #expect(manager.state.sensorLifeDays == 15)
        #expect(manager.standby?.state.sensorLifeDays == 15)

        // Kept across a relaunch and a change of transmitters.
        let restored = try #require(G6CGMManagerState(rawValue: manager.state.rawValue))
        #expect(restored.extendedSessionDays == 15)
        #expect(restored.sessionLengthMode == .extended)
        #expect(manager.useStandbyForDosing())
        #expect(manager.state.extendedSessionDays == 15)
        #expect(manager.standby?.state.extendedSessionDays == 15)

        // What the transmitter allows is the limit.
        var capped = G6Pair.running(G6Pair.first, readings: [])
        capped.extendedSessionDays = 45
        capped.followMode(.extended, days: 30)
        #expect(capped.sensorLifeDays == 30)
    }

    @Test("A transmitter that stays away is noticed: after a reset sooner than otherwise") func silence() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var progress = G6ClockAlignmentProgress(startedAt: start, target: 10)
        #expect(progress.lastContact == start)
        #expect(!progress.isSilent(now: start.addingTimeInterval(9 * 60)))
        #expect(progress.isSilent(now: start.addingTimeInterval(10 * 60)))

        progress.lastHeardAt = start.addingTimeInterval(120)
        progress.lastResetWrittenAt = start.addingTimeInterval(125)
        progress.resetsWritten = 1
        #expect(progress.lastContact == start.addingTimeInterval(125))
        #expect(!progress.isSilent(now: start.addingTimeInterval(125 + 3 * 60)))
        #expect(progress.isSilent(now: start.addingTimeInterval(125 + 4 * 60)))

        // Held open for the next reset: connected, not silent.
        progress.nextResetAt = start.addingTimeInterval(130)
        #expect(!progress.isSilent(now: start.addingTimeInterval(3600)))

        let restored = G6ClockAlignmentProgress(rawValue: progress.rawValue)
        #expect(restored?.lastHeardAt == progress.lastHeardAt)
        #expect(restored?.lastResetWrittenAt == progress.lastResetWrittenAt)
    }

    @Test("Progress and result survive a relaunch") func progressIsSaved() throws {
        let asked = Date(timeIntervalSince1970: 1_800_000_000)
        var state = G6Pair.running(G6Pair.first, readings: [])
        state.clockAlignment = G6ClockAlignmentProgress(
            startedAt: asked,
            heardAt: asked.addingTimeInterval(120),
            target: 4,
            resetsWritten: 2,
            lastResetAt: asked.addingTimeInterval(300),
            holdFailures: 1,
            nextResetAt: asked.addingTimeInterval(400),
            finishAt: asked.addingTimeInterval(420)
        )
        state.clockAlignmentResult = G6ClockAlignmentResult(outcome: .aligned, date: asked, target: 4, phase: 5.5, resets: 3)

        let restored = try #require(G6CGMManagerState(rawValue: state.rawValue))
        // A hold does not outlive the app run it was in.
        var expected = try #require(state.clockAlignment)
        expected.nextResetAt = nil
        #expect(restored.clockAlignment == expected)
        #expect(restored.clockAlignmentResult == state.clockAlignmentResult)
    }
}
