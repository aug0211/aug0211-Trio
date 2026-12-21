import CoreData
import Foundation
import LoopKit
import Testing

@testable import Trio

@Suite("Primary glucose", .serialized) struct PrimaryGlucoseTests {
    private func reading(
        _ context: NSManagedObjectContext,
        raw: Int16,
        smoothed: Decimal?,
        isManual: Bool = false
    ) -> GlucoseStored {
        let glucose = GlucoseStored(context: context)
        glucose.id = UUID()
        glucose.date = Date(timeIntervalSince1970: 1_800_000_000)
        glucose.glucose = raw
        glucose.smoothedGlucose = smoothed.map { NSDecimalNumber(decimal: $0) }
        glucose.isManual = isManual
        glucose.direction = "Flat"
        return glucose
    }

    @Test("The primary value is smoothed only with smoothing on and a smoothed value") func primaryValue() async throws {
        let context = try await CoreDataStack.createForTests().newTaskContext()
        await context.perform {
            let cgm = reading(context, raw: 111, smoothed: 98.4)
            #expect(cgm.primaryGlucose(smoothing: true) == 98)
            #expect(cgm.primaryGlucoseKind(smoothing: true) == .smoothed)
            #expect(cgm.primaryGlucose(smoothing: false) == 111)
            #expect(cgm.primaryGlucoseKind(smoothing: false) == .raw)

            let unsmoothed = reading(context, raw: 111, smoothed: nil)
            #expect(unsmoothed.primaryGlucose(smoothing: true) == 111)
            #expect(unsmoothed.primaryGlucoseKind(smoothing: true) == .raw)

            let zero = reading(context, raw: 111, smoothed: 0)
            #expect(zero.primaryGlucoseKind(smoothing: true) == .raw)

            let finger = reading(context, raw: 107, smoothed: 99, isManual: true)
            #expect(finger.primaryGlucose(smoothing: true) == 107)
            #expect(finger.primaryGlucoseKind(smoothing: true) == .raw)
        }
    }

    @Test("Nightscout entries carry the primary value in sgv and the raw value in rawSgv") func nightscoutEntry() async throws {
        let context = try await CoreDataStack.createForTests().newTaskContext()
        let (smoothedJSON, rawJSON, fingerJSON) = try await context.perform {
            let cgm = reading(context, raw: 111, smoothed: 98)
            let finger = reading(context, raw: 107, smoothed: nil, isManual: true)
            func json(_ entry: BloodGlucose) throws -> [String: Any] {
                let data = try JSONCoding.encoder.encode(entry)
                return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            return try (
                json(BaseGlucoseStorage.nightscoutEntry(for: cgm, smoothing: true)),
                json(BaseGlucoseStorage.nightscoutEntry(for: cgm, smoothing: false)),
                json(BaseGlucoseStorage.nightscoutEntry(for: finger, smoothing: true))
            )
        }
        #expect(smoothedJSON["sgv"] as? Int == 98)
        #expect(smoothedJSON["glucose"] as? Int == 98)
        #expect(smoothedJSON["rawSgv"] as? Int == 111)
        #expect(smoothedJSON["unfiltered"] as? Int == 111)
        #expect(smoothedJSON["sgvKind"] as? String == "smoothed")

        #expect(rawJSON["sgv"] as? Int == 111)
        #expect(rawJSON["rawSgv"] as? Int == 111)
        #expect(rawJSON["sgvKind"] as? String == "raw")

        #expect(fingerJSON["mbg"] as? Int == 107)
        #expect(fingerJSON["sgvKind"] == nil)
        #expect(fingerJSON["rawSgv"] == nil)
    }

    @Test("Entries without the new fields leave them out") func oldEntriesUnchanged() throws {
        let entry = BloodGlucose(sgv: 120, date: 1_800_000_000_000, dateString: Date(timeIntervalSince1970: 1_800_000_000))
        let data = try JSONCoding.encoder.encode(entry)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["rawSgv"] == nil)
        #expect(json["sgvKind"] == nil)

        let decoded = try JSONCoding.decoder.decode(
            BloodGlucose.self,
            from: Data(
                #"{"sgv":98,"rawSgv":111.0,"sgvKind":"smoothed","date":1800000000000,"dateString":"2027-01-15T08:00:00.000Z"}"#
                    .utf8
            )
        )
        #expect(decoded.rawSgv == 111)
        #expect(decoded.sgvKind == "smoothed")
    }

    @Test("Readings fetched from Nightscout are stored with the CGM's raw value") func storableReading() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let smoothed = BloodGlucose(
            sgv: 98, date: 1_800_000_000_000, dateString: date, glucose: 98, rawSgv: 111, sgvKind: "smoothed"
        )
        let stored = BaseNightscoutManager.storableReading(smoothed)
        #expect(stored.sgv == 111)
        #expect(stored.glucose == 111)
        #expect(stored.rawSgv == nil)
        #expect(stored.sgvKind == nil)

        let plain = BloodGlucose(sgv: 120, date: 1_800_000_000_000, dateString: date, glucose: 120)
        #expect(BaseNightscoutManager.storableReading(plain).sgv == 120)

        let finger = BloodGlucose(mbg: 107, date: 1_800_000_000_000, dateString: date, glucose: 107, rawSgv: 107)
        #expect(BaseNightscoutManager.storableReading(finger).mbg == 107)
        #expect(BaseNightscoutManager.storableReading(finger).glucose == 107)
    }

    @Test("Held readings wait for their smoothing pass, and a hold lapses") func gate() {
        let gate = GlucoseSmoothingGate()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let now = Date()
        #expect(!gate.isHeld(date, now: now))

        gate.hold([date], now: now)
        #expect(gate.isHeld(date, now: now))
        #expect(!gate.isHeld(date.addingTimeInterval(1), now: now))
        #expect(!gate.isHeld(nil, now: now))

        final class Count: @unchecked Sendable { var value = 0 }
        let posted = Count()
        let observer = Foundation.NotificationCenter.default.addObserver(
            forName: .glucoseSmoothingDidFinish,
            object: nil,
            queue: nil
        ) { _ in posted.value += 1 }
        defer { Foundation.NotificationCenter.default.removeObserver(observer) }

        gate.release([date])
        #expect(!gate.isHeld(date, now: now))
        #expect(posted.value == 1)
        gate.release([date])
        #expect(posted.value == 1, "nothing was held")

        gate.hold([date], now: now)
        #expect(!gate.isHeld(date, now: now.addingTimeInterval(GlucoseSmoothingGate.maximumHold)))
    }

    @Test("set_smoothing decodes, is advertised, and its reply carries smoothing") func setSmoothingCommand() throws {
        let json = #"{"user":"Dad","command_type":"set_smoothing","timestamp":1800000000,"enabled":true,"command_id":"s1"}"#
        let payload = try JSONDecoder().decode(CommandPayload.self, from: Data(json.utf8))
        #expect(payload.commandType == .setSmoothing)
        #expect(payload.enabled == true)
        #expect(TrioRemoteControl.CommandType.supported.map(\.rawValue).contains("set_smoothing"))

        let off = try JSONDecoder().decode(
            CommandPayload.self,
            from: Data(#"{"user":"Dad","command_type":"set_smoothing","timestamp":1800000000,"enabled":false}"#.utf8)
        )
        #expect(HandledRemoteCommands.contentKey(of: off) != HandledRemoteCommands.contentKey(of: payload))

        let reply = RemoteNotificationResponseManager.NotificationPayload(
            aps: .init(alert: .init(title: "Command Successful", body: "Glucose smoothing turned on.")),
            commandStatus: "success",
            commandType: "set_smoothing",
            timestamp: 1_800_000_000,
            commandId: "s1",
            mealId: nil,
            result: nil,
            smoothing: true
        )
        let replyJSON = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any]
        )
        #expect(replyJSON["smoothing"] as? Bool == true)
        #expect(replyJSON["calibration"] == nil)
    }

    @Test("Urgent Low judges the lower of smoothed and raw, other alarms the primary value") func alarmValue() {
        #expect(GlucoseAlertCoordinator.alarmValue(for: .urgentLow, primary: 58, raw: 52) == 52)
        #expect(GlucoseAlertCoordinator.alarmValue(for: .urgentLow, primary: 52, raw: 58) == 52)
        #expect(GlucoseAlertCoordinator.alarmValue(for: .low, primary: 72, raw: 66) == 72)
        #expect(GlucoseAlertCoordinator.alarmValue(for: .high, primary: 175, raw: 185) == 175)
    }

    @Test("CGM arrows map to Dexcom Share's trends") func shareTrend() {
        #expect(DexcomShareUploadRelay.shareTrend(.doubleUp) == .upUpUp)
        #expect(DexcomShareUploadRelay.shareTrend(.singleUp) == .upUp)
        #expect(DexcomShareUploadRelay.shareTrend(.fortyFiveUp) == .up)
        #expect(DexcomShareUploadRelay.shareTrend(.flat) == .flat)
        #expect(DexcomShareUploadRelay.shareTrend(.fortyFiveDown) == .down)
        #expect(DexcomShareUploadRelay.shareTrend(.singleDown) == .downDown)
        #expect(DexcomShareUploadRelay.shareTrend(.doubleDown) == .downDownDown)
        #expect(DexcomShareUploadRelay.shareTrend(.notComputable) == nil)
        #expect(DexcomShareUploadRelay.shareTrend(nil) == nil)
    }

    @Test("Device status says whether smoothing is on") func deviceStatus() throws {
        let status = OpenAPSStatus(
            iob: nil,
            suggested: nil,
            enacted: nil,
            version: "1.0",
            recommendedBolus: nil,
            dosingMode: "closedLoop",
            smoothGlucose: true
        )
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        #expect(json["smoothGlucose"] as? Bool == true)
    }
}
