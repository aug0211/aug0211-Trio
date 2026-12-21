import Foundation
import G6SensorCore
import G7SensorKit
import Testing

@testable import Trio

@Suite("Remote CGM calibration") struct RemoteCalibrationTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var measured: Date { now.addingTimeInterval(-60) }

    @Test("A calibrate command decodes its value and finger-stick time") func decodesPayload() throws {
        let json = #"{"user":"Dad","command_type":"calibrate","timestamp":1800000000,"calibration_glucose":112,"measured_at":1799999940,"command_id":"c1"}"#
        let payload = try JSONDecoder().decode(CommandPayload.self, from: Data(json.utf8))
        #expect(payload.commandType == .calibrate)
        #expect(payload.calibrationGlucose == 112)
        #expect(payload.measuredAt == 1_799_999_940)
        #expect(TrioRemoteControl.CommandType.supported.map(\.rawValue).contains("calibrate"))
    }

    @Test("Values and finger-stick times the sensor cannot take are refused") func refusesUnusableValues() {
        let problem = { (glucose: Int, age: TimeInterval) in
            TrioRemoteControl.calibrationValueProblem(glucose: glucose, measuredAt: now.addingTimeInterval(-age), now: now)
        }
        #expect(problem(112, 60) == nil)
        #expect(problem(39, 60) != nil)
        #expect(problem(401, 60) != nil)
        #expect(problem(112, 6 * 60) != nil, "older than the 5 minutes G7 and G6 accept")
        #expect(problem(112, -5 * 60) != nil, "in the future")
        #expect(problem(112, -60) == nil, "a minute ahead is clock difference")
    }

    @Test("G7 outcomes map to statuses") func g7Outcomes() {
        let outcome = { (record: G7CalibrationRecord?) in
            RemoteCalibrationTarget.g7Outcome(record, glucose: 112, measuredAt: measured)
        }
        #expect(outcome(G7CalibrationRecord(glucose: 112, enteredAt: measured)) == nil, "still waiting")
        #expect(outcome(G7CalibrationRecord(glucose: 112, enteredAt: measured, outcome: .accepted(at: now)))?.status == .accepted)
        #expect(outcome(G7CalibrationRecord(glucose: 112, enteredAt: measured, outcome: .expired(at: now)))?.status == .expired)
        #expect(outcome(G7CalibrationRecord(glucose: 112, enteredAt: measured, outcome: .rejected(status: 0xFFFF, at: now)))?
            .status == .rejected)
        #expect(outcome(G7CalibrationRecord(glucose: 140, enteredAt: now))?.status == .replaced)
    }

    @Test("G6 outcomes map to statuses") func g6Outcomes() {
        let mine = Command.calibrateSensor(toMgDL: 112, at: measured)
        let newer = Command.calibrateSensor(toMgDL: 140, at: now)
        let outcome = { (pending: [Command], undelivered: [(Command, UndeliveredCommand.Reason)]) in
            RemoteCalibrationTarget.g6Outcome(pending: pending, undelivered: undelivered, glucose: 112, measuredAt: measured)
        }
        #expect(outcome([mine], []) == nil, "still queued")
        #expect(outcome([], [(mine, .expired)])?.status == .expired)
        #expect(outcome([], [(mine, .sendFailed)])?.status == .rejected)
        #expect(outcome([newer], [])?.status == .replaced)
        #expect(outcome([], [])?.status == .accepted, "left the queue without failing")
    }

    @Test("Replies carry the calibration status, other replies leave it out") func replyJSON() throws {
        var payload = RemoteNotificationResponseManager.NotificationPayload(
            aps: .init(alert: .init(title: "t", body: "b")),
            commandStatus: "success",
            commandType: "calibrate",
            timestamp: 1,
            commandId: "c1",
            mealId: nil,
            result: nil
        )
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        #expect(plain?["calibration"] == nil)

        payload.calibration = RemoteCalibrationStatus(status: .queued, glucose: 112, measuredAt: 1_799_999_940, reason: nil)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        let calibration = json?["calibration"] as? [String: Any]
        #expect(calibration?["status"] as? String == "queued")
        #expect(calibration?["glucose"] as? Int == 112)
        #expect(calibration?["measured_at"] as? Double == 1_799_999_940)
        #expect(json?["command_id"] as? String == "c1")
    }
}
