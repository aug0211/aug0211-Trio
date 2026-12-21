import Foundation

/// Remote Smooth Glucose Value switch (`set_smoothing`, with `enabled`). Every reply carries
/// `smoothing`, the setting after the command, so the sender's toggle shows where Trio stands
/// even when the command is refused or changes nothing.
extension TrioRemoteControl {
    func handleSetSmoothingCommand(_ payload: CommandPayload) async {
        let current = settings.settings.smoothGlucose
        guard let enabled = payload.enabled else {
            await logError(
                "Glucose smoothing unchanged: the command does not say on or off.",
                payload: payload,
                smoothing: current
            )
            return
        }

        let state = enabled ? "on" : "off"
        guard enabled != current else {
            await logSuccess(
                "Remote glucose smoothing: already \(state). \(payload.humanReadableDescription())",
                payload: payload,
                customNotificationMessage: "Glucose smoothing is already \(state).",
                smoothing: current
            )
            return
        }

        // Saving the setting smooths the stored readings when it turns on (FetchGlucoseManager),
        // and the next loop doses from, and uploads, the new primary value.
        settings.settings.smoothGlucose = enabled
        let now = settings.settings.smoothGlucose
        await logSuccess(
            "Remote glucose smoothing turned \(state). \(payload.humanReadableDescription())",
            payload: payload,
            customNotificationMessage: "Glucose smoothing turned \(state).",
            smoothing: now
        )
        await nightscoutManager.uploadNoteTreatment(note: "Glucose smoothing turned \(state) remotely by \(payload.user).")
    }
}
