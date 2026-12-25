import Foundation
import G6SensorKit

/// Remote change of the sensor Trio loops from (`swap_sensor`).
///
/// The G6 plugin can read two transmitters: the one Trio loops from, and a second one, the next sensor while it
/// warms up or the last one while it still runs. This command makes the second one the sensor Trio loops from,
/// and the first the second; both go on being read. It is the plugin's "Use This Sensor for Looping" button,
/// sent from a follower's phone.
///
/// With `transmitter`, the command names the sensor to end up on, so sending it twice changes nothing the second
/// time. Without it, the command changes to the other sensor, whichever that is.
///
/// Trio refuses when it reads one sensor only, or when the other sensor has no current reading to take over
/// with. Every reply carries `sensors`: the two transmitters after the command. The change itself is noted in
/// Nightscout where every change is, by `PluginSource`, with the sender's name.
extension TrioRemoteControl {
    func handleSwapSensorCommand(_ payload: CommandPayload) async {
        guard let manager = fetchGlucoseManager.cgmManager as? G6SensorKit.G6CGMManager else {
            await logError("Sensor not changed: Trio's CGM is not a Dexcom G6 that it reads itself.", payload: payload)
            return
        }

        func status(swapped: Bool) -> RemoteSensorSwapStatus {
            RemoteSensorSwapStatus(
                active: manager.state.transmitterID,
                secondary: manager.standby?.state.transmitterID,
                swapped: swapped
            )
        }

        guard let standby = manager.standby else {
            await logError(
                "Sensor not changed: Trio reads one sensor only. Prepare the next sensor in Trio's CGM settings first.",
                payload: payload,
                sensors: status(swapped: false)
            )
            return
        }

        let active = manager.state.transmitterID
        let other = standby.state.transmitterID

        if let wanted = payload.transmitter?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty {
            if Self.transmitter(active, isNamedBy: wanted) {
                await logSuccess(
                    "Remote sensor swap: already looping from transmitter \(active). \(payload.humanReadableDescription())",
                    payload: payload,
                    customNotificationMessage: "Trio already loops from the sensor on transmitter \(active).",
                    sensors: status(swapped: false)
                )
                return
            }
            guard Self.transmitter(other, isNamedBy: wanted) else {
                await logError(
                    "Sensor not changed: Trio does not read transmitter \(wanted). It reads \(active) and \(other).",
                    payload: payload,
                    sensors: status(swapped: false)
                )
                return
            }
        }

        // The Nightscout note for the change says who asked for it.
        GlucoseSensorSwitch.requestedBy = payload.user
        guard manager.standbyIsReadyForDosing, manager.useStandbyForDosing() else {
            _ = GlucoseSensorSwitch.requestedBy
            await logError(
                "Sensor not changed: the sensor on transmitter \(other) has no current reading. \(Self.describe(standby.state))",
                payload: payload,
                sensors: status(swapped: false)
            )
            return
        }

        await logSuccess(
            "Remote sensor swap: now looping from transmitter \(other); \(active) is the second sensor. \(payload.humanReadableDescription())",
            payload: payload,
            customNotificationMessage: "Trio now loops from the sensor on transmitter \(other). Looping pauses until it gives two readings. Transmitter \(active) is the secondary sensor.",
            sensors: status(swapped: true)
        )
    }

    /// Whether `name` is this transmitter's ID or the end of it, ignoring case: "8L4CWX", "4CWX" and "wx" all
    /// name 8L4CWX.
    static func transmitter(_ transmitterID: String, isNamedBy name: String) -> Bool {
        let name = name.uppercased()
        guard name.count >= 2 else { return false }
        return transmitterID.uppercased().hasSuffix(name)
    }

    /// Why a sensor cannot take over, for the reply.
    private static func describe(_ state: G6CGMManagerState) -> String {
        if state.clockAlignment != nil || state.hasPendingSessionStart {
            return "Its session is starting."
        }
        guard state.hasActiveSession else {
            return "It has no sensor session."
        }
        if state.isInWarmup {
            return "It is warming up."
        }
        guard let reading = state.latestReading else {
            return "It has given no reading yet."
        }
        let minutes = Int(Date().timeIntervalSince(reading.date) / 60)
        return "Its last reading is \(minutes) minutes old."
    }
}
