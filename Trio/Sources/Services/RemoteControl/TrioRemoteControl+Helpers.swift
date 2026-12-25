import Foundation

extension TrioRemoteControl {
    /// `logMessage`, when given, is logged in place of the note.
    func logError(
        _ errorMessage: String,
        payload: CommandPayload? = nil,
        ack: RemoteCommandAck? = nil,
        logMessage: String? = nil,
        calibration: RemoteCalibrationStatus? = nil,
        smoothing: Bool? = nil,
        sensors: RemoteSensorSwapStatus? = nil
    ) async {
        var note = errorMessage
        if let payload = payload {
            note += " Details: \(payload.humanReadableDescription())"

            await RemoteNotificationResponseManager.shared.sendResponseNotification(
                to: payload.replyAddresses,
                commandType: payload.commandType,
                success: false,
                message: errorMessage,
                ack: ack,
                commandId: payload.commandId,
                calibration: calibration,
                smoothing: smoothing,
                sensors: sensors
            )
        }
        warning(.remote, logMessage ?? note)
        await nightscoutManager.uploadNoteTreatment(note: note)
    }

    func logSuccess(
        _ message: String,
        payload: CommandPayload,
        customNotificationMessage: String? = nil,
        ack: RemoteCommandAck? = nil,
        calibration: RemoteCalibrationStatus? = nil,
        smoothing: Bool? = nil,
        sensors: RemoteSensorSwapStatus? = nil
    ) async {
        info(.remote, message)

        await RemoteNotificationResponseManager.shared.sendResponseNotification(
            to: payload.replyAddresses,
            commandType: payload.commandType,
            success: true,
            message: customNotificationMessage ?? "Command successful",
            ack: ack,
            commandId: payload.commandId,
            calibration: calibration,
            smoothing: smoothing,
            sensors: sensors
        )
    }
}
