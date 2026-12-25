import Foundation
import Testing

@testable import Trio

@Suite("Glucose sensor switch") struct GlucoseSensorSwitchTests {
    private let change = Date(timeIntervalSince1970: 1_800_000_000)

    private func minutes(_ offset: Double) -> Date {
        change.addingTimeInterval(offset * 60)
    }

    // MARK: Readings a trend may be taken from

    @Test("With the newest reading from after the change, only readings from after it count") func afterTheChange() {
        let readings = [-15, -10, -5, 4, 9].map(minutes)
        let current = GlucoseSensorSwitch.currentSensorReadings(readings, since: change) { $0 }
        #expect(current == [minutes(4), minutes(9)])
    }

    @Test("The reading at the change itself is the new sensor's") func atTheChange() {
        let readings = [-5, 0].map(minutes)
        #expect(GlucoseSensorSwitch.currentSensorReadings(readings, since: change) { $0 } == [minutes(0)])
    }

    @Test("With the newest reading from before the change, all are the old sensor's") func beforeTheChange() {
        let readings = [-15, -10, -5, -0.5].map(minutes)
        #expect(GlucoseSensorSwitch.currentSensorReadings(readings, since: change) { $0 } == readings)
    }

    @Test("Without a change, or without readings, nothing is left out") func noChange() {
        let readings = [-15, -10, -5, 4].map(minutes)
        #expect(GlucoseSensorSwitch.currentSensorReadings(readings, since: nil) { $0 } == readings)
        #expect(GlucoseSensorSwitch.currentSensorReadings([Date](), since: change) { $0 }.isEmpty)
    }

    @Test("The order of the readings does not matter") func anyOrder() {
        let readings = [9, -10, 4, -5].map(minutes)
        #expect(GlucoseSensorSwitch.currentSensorReadings(readings, since: change) { $0 } == [minutes(9), minutes(4)])
    }

    // MARK: The loop's wait

    @Test("The loop waits until the new sensor has given two readings") func waitsForTwo() {
        let old = [-15, -10, -5, -0.1].map(minutes)

        let none = GlucoseSensorSwitch.holdReason(readingDates: old, since: change, now: minutes(2))
        #expect(none?.contains("first two readings") == true)

        let one = GlucoseSensorSwitch.holdReason(readingDates: old + [minutes(4.9)], since: change, now: minutes(5))
        #expect(one?.contains("second reading") == true)

        let two = GlucoseSensorSwitch.holdReason(readingDates: old + [minutes(4.9), minutes(9.9)], since: change, now: minutes(10))
        #expect(two == nil)
    }

    @Test("No wait when the old sensor was silent for long before the change") func oldSensorSilent() {
        let old = [-70, -65, -60].map(minutes)
        #expect(GlucoseSensorSwitch.holdReason(readingDates: old, since: change, now: minutes(1)) == nil)
        #expect(GlucoseSensorSwitch.holdReason(readingDates: old + [minutes(3)], since: change, now: minutes(4)) == nil)
        #expect(GlucoseSensorSwitch.holdReason(readingDates: [], since: change, now: minutes(1)) == nil)
    }

    @Test("No wait once the change is 45 minutes ago, or without one") func noLongerRecent() {
        let old = [-15, -10, -5].map(minutes)
        #expect(GlucoseSensorSwitch.holdReason(readingDates: old, since: change, now: minutes(44)) != nil)
        #expect(GlucoseSensorSwitch.holdReason(readingDates: old, since: change, now: minutes(45)) == nil)
        #expect(GlucoseSensorSwitch.holdReason(readingDates: old, since: nil, now: minutes(1)) == nil)
    }

    // MARK: The date

    /// Far in the future, so readings other suites build while this runs are all before it and none is left out.
    private static let recorded = Date(timeIntervalSince1970: 4_102_444_800)

    @Test("A change is recorded once, and nil and repeats change nothing") func recordsAChangeOnce() {
        GlucoseSensorSwitch.reset()
        #expect(GlucoseSensorSwitch.date == nil)
        #expect(!GlucoseSensorSwitch.record(nil))
        #expect(GlucoseSensorSwitch.record(Self.recorded))
        #expect(GlucoseSensorSwitch.date == Self.recorded)
        #expect(!GlucoseSensorSwitch.record(Self.recorded))
        #expect(!GlucoseSensorSwitch.record(nil))
        #expect(GlucoseSensorSwitch.date == Self.recorded)
        #expect(UserDefaults.standard.object(forKey: "GlucoseSensorSwitch.date") as? Date == Self.recorded)

        GlucoseSensorSwitch.reset()
        #expect(GlucoseSensorSwitch.date == nil)
        #expect(UserDefaults.standard.object(forKey: "GlucoseSensorSwitch.date") == nil)
    }

    @Test("A note waits until it is taken, by one taker, and not for ever") func pendingNote() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = GlucoseSensorSwitch.takePendingNote()
        GlucoseSensorSwitch.keepPendingNote("changed", now: now)
        let taken = GlucoseSensorSwitch.takePendingNote(now: now.addingTimeInterval(60))
        #expect(taken?.note == "changed")
        #expect(taken?.date == now)
        #expect(GlucoseSensorSwitch.takePendingNote(now: now) == nil)

        // Given back after a failed upload, with the time of the change.
        GlucoseSensorSwitch.keepPendingNote("changed", now: now)
        #expect(GlucoseSensorSwitch.takePendingNote(now: now.addingTimeInterval(7 * 60 * 60)) == nil)
        #expect(GlucoseSensorSwitch.takePendingNote(now: now) == nil)
    }

    @Test("Transmitters read lately are remembered for log exports") func rememberedTransmitters() {
        UserDefaults.standard.removeObject(forKey: "GlucoseSensorSwitch.transmitterIDs")
        GlucoseSensorSwitch.remember(transmitterIDs: ["8AAAA1", "8BBBB2"])
        GlucoseSensorSwitch.remember(transmitterIDs: ["8BBBB2", "", "8CCCC3"])
        #expect(GlucoseSensorSwitch.rememberedTransmitterIDs == ["8AAAA1", "8BBBB2", "8CCCC3"])
        UserDefaults.standard.removeObject(forKey: "GlucoseSensorSwitch.transmitterIDs")
    }

    @Test("The note for followers names the sensor in use, the secondary, and who asked") func note() {
        #expect(
            GlucoseSensorSwitch.note(active: "8LW6JL", secondary: "8L4CWX", requestedBy: "Dad")
                == "CGM sensor changed remotely by Dad: Trio now loops from transmitter 8LW6JL. Transmitter 8L4CWX is the secondary sensor."
        )
        #expect(
            GlucoseSensorSwitch.note(active: "8LW6JL", secondary: nil, requestedBy: nil)
                == "CGM sensor changed in Trio: Trio now loops from transmitter 8LW6JL."
        )
    }
}

@Suite("Remote sensor swap") struct RemoteSensorSwapTests {
    @Test("swap_sensor decodes, with or without a transmitter, and is advertised") func decodes() throws {
        let named = try JSONDecoder().decode(
            CommandPayload.self,
            from: Data(#"{"user":"Dad","command_type":"swap_sensor","timestamp":1800000000,"transmitter":"8L4CWX","command_id":"w1"}"#.utf8)
        )
        #expect(named.commandType == .swapSensor)
        #expect(named.transmitter == "8L4CWX")
        #expect(named.humanReadableDescription().contains("8L4CWX"))

        let other = try JSONDecoder().decode(
            CommandPayload.self,
            from: Data(#"{"user":"Dad","command_type":"swap_sensor","timestamp":1800000000}"#.utf8)
        )
        #expect(other.commandType == .swapSensor)
        #expect(other.transmitter == nil)
        #expect(other.humanReadableDescription().contains("other sensor"))

        #expect(TrioRemoteControl.CommandType.supported.map(\.rawValue).contains("swap_sensor"))
        #expect(HandledRemoteCommands.contentKey(of: named) != HandledRemoteCommands.contentKey(of: other))
    }

    @Test("A transmitter is named by its ID or the end of it") func namesATransmitter() {
        #expect(TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "8L4CWX"))
        #expect(TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "8l4cwx"))
        #expect(TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "4CWX"))
        #expect(TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "wx"))
        #expect(!TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "X"))
        #expect(!TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "8LW6JL"))
        #expect(!TrioRemoteControl.transmitter("8L4CWX", isNamedBy: "JL"))
        #expect(!TrioRemoteControl.transmitter("8L4CWX", isNamedBy: ""))
    }

    @Test("The reply says which sensor Trio loops from after the command") func reply() throws {
        let reply = RemoteNotificationResponseManager.NotificationPayload(
            aps: .init(alert: .init(title: "Command Successful", body: "Trio now loops from the sensor on transmitter 8LW6JL.")),
            commandStatus: "success",
            commandType: "swap_sensor",
            timestamp: 1_800_000_000,
            commandId: "w1",
            mealId: nil,
            result: nil,
            sensors: RemoteSensorSwapStatus(active: "8LW6JL", secondary: "8L4CWX", swapped: true)
        )
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
        let sensors = try #require(json["sensors"] as? [String: Any])
        #expect(sensors["active"] as? String == "8LW6JL")
        #expect(sensors["secondary"] as? String == "8L4CWX")
        #expect(sensors["swapped"] as? Bool == true)
        #expect(json["smoothing"] == nil)

        let plain = RemoteNotificationResponseManager.NotificationPayload(
            aps: .init(alert: .init(title: "Command Successful", body: "Done.")),
            commandStatus: "success",
            commandType: "bolus",
            timestamp: 1_800_000_000,
            commandId: nil,
            mealId: nil,
            result: nil
        )
        let plainJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        #expect(plainJSON["sensors"] == nil)
    }

    @Test("Followers are told about the second sensor only while its reading is current") func deviceStatus() {
        let read = Date(timeIntervalSince1970: 1_800_000_000)
        let sensors = NightscoutCGMSensors(active: "8L4CWX", secondary: "8LW6JL", secondaryReady: true, secondaryGlucose: 151, secondaryDate: read)

        #expect(sensors.checked(at: read.addingTimeInterval(6 * 60)) == sensors)

        let later = sensors.checked(at: read.addingTimeInterval(12 * 60))
        #expect(!later.secondaryReady)
        #expect(later.secondaryGlucose == nil)
        #expect(later.secondaryDate == nil)
        #expect(later.active == "8L4CWX")
        #expect(later.secondary == "8LW6JL")

        let none = NightscoutCGMSensors(active: "8L4CWX", secondary: "8LW6JL", secondaryReady: false, secondaryGlucose: nil, secondaryDate: nil)
        #expect(none.checked(at: read) == none)
    }

    @Test("Followers are always told which sensor Trio loops from, with or without a second one") func activeAlways() throws {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let alone = NightscoutCGMSensors(active: "8L4CWX", secondaryReady: false)
        #expect(alone.checked(at: since) == alone)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let aloneJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(alone)) as? [String: Any])
        #expect(aloneJSON["active"] as? String == "8L4CWX")
        #expect(aloneJSON["secondaryReady"] as? Bool == false)
        #expect(aloneJSON["secondary"] == nil)
        #expect(aloneJSON["activeSince"] == nil)
        #expect(aloneJSON["secondaryGlucose"] == nil)

        let pair = NightscoutCGMSensors(
            active: "8LW6JL",
            activeSince: since,
            secondary: "8L4CWX",
            secondaryReady: true,
            secondaryGlucose: 151,
            secondaryDate: since.addingTimeInterval(60)
        )
        let pairJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(pair)) as? [String: Any])
        #expect(pairJSON["active"] as? String == "8LW6JL")
        #expect(pairJSON["secondary"] as? String == "8L4CWX")
        #expect(pairJSON["secondaryReady"] as? Bool == true)
        #expect(pairJSON["secondaryGlucose"] as? Int == 151)
        #expect(pairJSON["activeSince"] as? Double == 1_800_000_000)
        #expect(pairJSON["activeSessionStart"] == nil)
    }
}
