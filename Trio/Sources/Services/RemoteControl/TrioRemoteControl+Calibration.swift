import Foundation
import G6SensorCore
import G6SensorKit
import G7SensorKit
import LoopKit

/// Remote CGM calibration (`calibrate`): a finger stick entered on a follower's phone, passed to
/// the sensor as if it had been entered in the CGM's own settings.
///
/// Trio checks only what decides whether the sensor can take it: a CGM that calibrates in Trio, a
/// running session past warmup, a value in range and a recent finger stick. Whether it is a good
/// moment to calibrate (glucose changing, insulin or carbs on board) is the sender's call: the
/// sender warns before sending, and Trio accepts every calibration that passes these checks.
///
/// The sender gets two replies with a `calibration` object: one when Trio refuses or queues the
/// calibration, and one when the sensor answers or the calibration ends unsent.
extension TrioRemoteControl {
    /// G7 and G6 both drop a calibration whose finger stick is more than 5 minutes old by the time
    /// it would go to the sensor, so an older one is refused at once.
    static let calibrationMaxAge: TimeInterval = 5 * 60
    /// The meter range G7 and G6 accept, mg/dL.
    static let calibrationRange = 40 ... 400

    func handleCalibrateCommand(_ payload: CommandPayload) async {
        let measuredAt = Date(timeIntervalSince1970: payload.measuredAt ?? payload.timestamp)
        guard let value = payload.calibrationGlucose else {
            await logError("Calibration refused: the command has no finger-stick value.", payload: payload)
            return
        }
        let glucose = Int(NSDecimalNumber(decimal: value).doubleValue.rounded())

        func refuse(_ reason: String) async {
            await logError(
                "Calibration refused: \(reason)",
                payload: payload,
                calibration: RemoteCalibrationStatus(
                    status: .refused,
                    glucose: glucose,
                    measuredAt: measuredAt.timeIntervalSince1970,
                    reason: reason
                )
            )
        }

        if let problem = Self.calibrationValueProblem(glucose: glucose, measuredAt: measuredAt, now: Date()) {
            await refuse(problem)
            return
        }

        let target: RemoteCalibrationTarget
        switch RemoteCalibrationTarget.resolve(fetchGlucoseManager.cgmManager) {
        case let .failure(problem):
            await refuse(problem.message)
            return
        case let .success(resolved):
            target = resolved
        }

        target.calibrate(glucose: glucose, at: measuredAt)
        let queued = RemoteCalibrationStatus(
            status: .queued,
            glucose: glucose,
            measuredAt: measuredAt.timeIntervalSince1970,
            reason: nil
        )
        await logSuccess(
            "Remote calibration of \(glucose) mg/dL queued for the \(target.name). \(payload.humanReadableDescription())",
            payload: payload,
            customNotificationMessage: "Calibration \(glucose) mg/dL sent to the \(target.name). " +
                "It applies at the sensor's next connection, within 5 minutes.",
            calibration: queued
        )

        let replyAddresses = payload.replyAddresses
        let commandId = payload.commandId
        Task.detached {
            let final = await target.awaitOutcome(glucose: glucose, measuredAt: measuredAt)
            info(.remote, "Remote calibration of \(glucose) mg/dL: \(final.status.rawValue)" +
                (final.reason.map { ", \($0)" } ?? ""))
            await RemoteNotificationResponseManager.shared.sendResponseNotification(
                to: replyAddresses,
                commandType: .calibrate,
                success: final.status == .accepted,
                message: TrioRemoteControl.calibrationOutcomeMessage(final, sensorName: target.name),
                commandId: commandId,
                calibration: final
            )
        }
    }

    /// Why a finger stick cannot calibrate, or nil when its value and time are usable.
    static func calibrationValueProblem(glucose: Int, measuredAt: Date, now: Date) -> String? {
        if !calibrationRange.contains(glucose) {
            let range = "\(calibrationRange.lowerBound)–\(calibrationRange.upperBound) mg/dL"
            return "\(glucose) mg/dL is outside the \(range) the sensor accepts."
        }
        let age = now.timeIntervalSince(measuredAt)
        if age < -futureTolerance {
            return "the finger-stick time is in the future."
        }
        if age > calibrationMaxAge {
            return "the finger stick is \(Int(age / 60)) minutes old; the sensor takes one only within 5 minutes of measuring it."
        }
        return nil
    }

    static func calibrationOutcomeMessage(_ outcome: RemoteCalibrationStatus, sensorName: String) -> String {
        let value = "Calibration \(outcome.glucose) mg/dL"
        switch outcome.status {
        case .accepted:
            return "\(value) accepted by the \(sensorName)."
        case .rejected:
            return "\(value) rejected by the \(sensorName)" + (outcome.reason.map { ": \($0)." } ?? ".")
        case .expired:
            return "\(value) not applied: " + (outcome.reason ?? "the sensor did not connect in time.")
        case .replaced:
            return "\(value) not applied: a newer calibration replaced it."
        case .unknown:
            return "\(value): " + (outcome.reason ?? "no answer from the \(sensorName).")
        case .queued,
             .refused:
            return value
        }
    }
}

/// The CGM a remote calibration goes to. Both sensors take a calibration at their next connection.
enum RemoteCalibrationTarget {
    case g7(G7SensorKit.G7CGMManager)
    case g6(G6SensorKit.G6CGMManager)

    /// How often the outcome is looked up, and how long Trio waits for one. Both sensors connect
    /// every 5 minutes and drop a calibration older than 5 minutes, so 12 minutes covers every case.
    static let pollInterval: TimeInterval = 15
    static let outcomeTimeout: TimeInterval = 12 * 60

    struct Problem: Error {
        let message: String
    }

    var name: String {
        switch self {
        case .g7: return "G7"
        case .g6: return "G6 transmitter"
        }
    }

    /// The current CGM, if it can take a calibration now.
    static func resolve(_ cgmManager: CGMManager?) -> Result<RemoteCalibrationTarget, Problem> {
        if let g7 = cgmManager as? G7SensorKit.G7CGMManager {
            guard g7.sessionMode == .direct else {
                return .failure(Problem(message: "the G7 is read through the Dexcom app; calibrate it in the Dexcom app."))
            }
            switch g7.lifecycleState {
            case .ok:
                return .success(.g7(g7))
            case .warmup:
                return .failure(Problem(message: "the G7 is warming up; it takes calibrations after warmup."))
            default:
                return .failure(Problem(message: "the G7 has no running session to calibrate."))
            }
        }
        if let g6 = cgmManager as? G6SensorKit.G6CGMManager {
            let state = g6.state
            guard !state.passiveModeEnabled else {
                return .failure(Problem(message: "the G6 is read through the Dexcom app; calibrate it in the Dexcom app."))
            }
            guard state.sensorStartDate != nil else {
                return .failure(Problem(message: "the G6 has no running session to calibrate."))
            }
            guard !state.isInWarmup else {
                return .failure(Problem(message: "the G6 is warming up; it takes calibrations after warmup."))
            }
            return .success(.g6(g6))
        }
        if cgmManager == nil {
            return .failure(Problem(message: "no CGM is set up in Trio."))
        }
        return .failure(Problem(message: "this CGM cannot be calibrated from Trio."))
    }

    func calibrate(glucose: Int, at date: Date) {
        switch self {
        case let .g7(manager):
            manager.calibrate(glucose: UInt16(glucose), at: date)
        case let .g6(manager):
            // The sender hears whether it got through, so the phone is not alerted as well.
            manager.enqueue(.calibrateSensor(toMgDL: Double(glucose), at: date), notifyIfUndelivered: false)
        }
    }

    /// Waits for the sensor's answer, or for the calibration to end unsent.
    func awaitOutcome(glucose: Int, measuredAt: Date) async -> RemoteCalibrationStatus {
        let deadline = Date().addingTimeInterval(Self.outcomeTimeout)
        while Date() < deadline {
            if let outcome = currentOutcome(glucose: glucose, measuredAt: measuredAt) {
                return outcome
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
        }
        return currentOutcome(glucose: glucose, measuredAt: measuredAt) ?? RemoteCalibrationStatus(
            status: .unknown,
            glucose: glucose,
            measuredAt: measuredAt.timeIntervalSince1970,
            reason: "no answer from the \(name) within \(Int(Self.outcomeTimeout / 60)) minutes."
        )
    }

    /// The outcome once there is one, nil while the calibration is still waiting.
    func currentOutcome(glucose: Int, measuredAt: Date) -> RemoteCalibrationStatus? {
        switch self {
        case let .g7(manager):
            return Self.g7Outcome(manager.calibration, glucose: glucose, measuredAt: measuredAt)
        case let .g6(manager):
            let state = manager.state
            return Self.g6Outcome(
                pending: state.pendingCommands.compactMap(Command.init(rawValue:)),
                undelivered: state.undeliveredCommands.map { ($0.entry.command, $0.reason) },
                glucose: glucose,
                measuredAt: measuredAt
            )
        }
    }

    static func g7Outcome(_ record: G7CalibrationRecord?, glucose: Int, measuredAt: Date) -> RemoteCalibrationStatus? {
        func status(_ status: RemoteCalibrationStatus.Status, _ reason: String? = nil) -> RemoteCalibrationStatus {
            RemoteCalibrationStatus(
                status: status,
                glucose: glucose,
                measuredAt: measuredAt.timeIntervalSince1970,
                reason: reason
            )
        }
        guard let record, Int(record.glucose) == glucose, abs(record.enteredAt.timeIntervalSince(measuredAt)) < 1 else {
            // The manager keeps one calibration: another one has taken this one's place.
            return status(.replaced, "a newer calibration replaced it before the G7 took it.")
        }
        switch record.outcome {
        case .pending:
            return nil
        case .accepted:
            return status(.accepted)
        case let .rejected(code, _):
            return status(.rejected, G7CalibrationRefusal(status: code).map(refusalReason) ?? "refused with status \(code)")
        case .expired:
            return status(.expired, "the G7 did not connect within 5 minutes of the finger stick.")
        }
    }

    static func g6Outcome(
        pending: [Command],
        undelivered: [(Command, UndeliveredCommand.Reason)],
        glucose: Int,
        measuredAt: Date
    ) -> RemoteCalibrationStatus? {
        func status(_ status: RemoteCalibrationStatus.Status, _ reason: String? = nil) -> RemoteCalibrationStatus {
            RemoteCalibrationStatus(
                status: status,
                glucose: glucose,
                measuredAt: measuredAt.timeIntervalSince1970,
                reason: reason
            )
        }
        func isThis(_ command: Command) -> Bool {
            guard case let .calibrateSensor(mgdl, date) = command else { return false }
            return Int(mgdl.rounded()) == glucose && abs(date.timeIntervalSince(measuredAt)) < 1
        }
        if pending.contains(where: isThis) {
            return nil
        }
        if let (_, reason) = undelivered.first(where: { isThis($0.0) }) {
            switch reason {
            case .expired:
                return status(.expired, "the G6 transmitter did not connect within 5 minutes of the finger stick.")
            case .sendFailed:
                return status(.rejected, "sending it to the G6 transmitter failed.")
            }
        }
        if pending.contains(where: { if case .calibrateSensor = $0 { return true } else { return false } }) {
            return status(.replaced, "a newer calibration replaced it before the transmitter got it.")
        }
        // Out of the queue without failing: the transmitter acknowledged it.
        return status(.accepted)
    }

    static func refusalReason(_ refusal: G7CalibrationRefusal) -> String {
        switch refusal {
        case .factoryCalibrated: return "it is using its factory calibration"
        case .outsideRange: return "the value is outside the range it accepts"
        case .timestampInFuture: return "the time is in the future"
        case .alreadyEntered,
             .duplicate: return "it already has this calibration"
        case .earlierThanSessionStart: return "the time is before the session started"
        case .notInOrder: return "it is older than the last calibration"
        case .disabled,
             .notPermitted: return "calibration is not allowed right now"
        case .calibrationBoundsFailed,
             .extremeOutlier: return "the value is too far from its own reading"
        case .stale: return "the reading is too old"
        case .acceptanceError,
             .unknown,
             .unspecified: return "it gave no reason"
        }
    }
}
