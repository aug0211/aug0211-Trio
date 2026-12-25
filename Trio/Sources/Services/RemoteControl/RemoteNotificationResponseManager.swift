import Foundation

/// Correlation data echoed back to the sender of a remote command.
struct RemoteCommandAck: Sendable {
    enum Result: String, Sendable {
        case deleted
        case updated
        case notFound = "not_found"
        case rejected
        case activated
        case saved
        case conflict
    }

    let commandId: String?
    let mealId: String?
    let result: Result
}

/// Where a remote calibration stands, sent with each reply to a `calibrate` command: first when
/// Trio refuses or queues it, then once more when the sensor answers or the calibration ends unsent.
struct RemoteCalibrationStatus: Encodable, Equatable, Sendable {
    enum Status: String, Encodable, Sendable {
        /// Trio did not pass it to the sensor (see `reason`).
        case refused
        /// Passed to the CGM; it reaches the sensor at its next connection, within about 5 minutes.
        case queued
        /// The sensor took it. A G6 transmitter only confirms receipt.
        case accepted
        /// The sensor refused it (see `reason`).
        case rejected
        /// Not sent: the sensor did not connect while the finger stick was recent enough.
        case expired
        /// A newer calibration took its place before the sensor got it.
        case replaced
        /// Trio heard nothing back about it in time.
        case unknown
    }

    let status: Status
    /// The finger-stick value, mg/dL.
    let glucose: Int
    /// When the finger stick was measured, seconds since 1970.
    let measuredAt: TimeInterval
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case status
        case glucose
        case measuredAt = "measured_at"
        case reason
    }
}

/// The two sensors the CGM reads, on a reply to a `swap_sensor` command: how things stand after it.
struct RemoteSensorSwapStatus: Encodable, Equatable, Sendable {
    /// Transmitter ID of the sensor Trio loops from.
    let active: String
    /// Transmitter ID of the second sensor. Nil when Trio reads one sensor only.
    let secondary: String?
    /// Whether this command changed the sensor Trio loops from.
    let swapped: Bool
}

class RemoteNotificationResponseManager {
    static let shared = RemoteNotificationResponseManager()

    private init() {}

    struct NotificationPayload: Encodable {
        let aps: APSPayload
        let commandStatus: String
        let commandType: String
        let timestamp: TimeInterval
        let commandId: String?
        let mealId: String?
        let result: String?
        /// Only on replies to a `calibrate` command; left out of the JSON otherwise.
        var calibration: RemoteCalibrationStatus? = nil
        /// Only on replies to a `set_smoothing` command: Smooth Glucose Value after the command.
        var smoothing: Bool? = nil
        /// Only on replies to a `swap_sensor` command: the two sensors after the command.
        var sensors: RemoteSensorSwapStatus? = nil

        enum CodingKeys: String, CodingKey {
            case aps
            case commandStatus = "command_status"
            case commandType = "command_type"
            case timestamp
            case commandId = "command_id"
            case mealId = "meal_id"
            case result
            case calibration
            case smoothing
            case sensors
        }
    }

    struct APSPayload: Encodable {
        let alert: Alert
        let sound: String = "default"
        /// Lets the sender's notification service extension handle the reply while the sender app is not running.
        let mutableContent: Int = 1

        enum CodingKeys: String, CodingKey {
            case alert
            case sound
            case mutableContent = "mutable-content"
        }
    }

    struct Alert: Encodable {
        let title: String
        let body: String
    }

    /// Sends the same reply to every address: the sender's iPhone and, for a command a watch
    /// sent, that watch. While the two are together the watch shows a reply identical to the
    /// iPhone's only once.
    func sendResponseNotification(
        to returnInfos: [CommandPayload.ReturnNotificationInfo],
        commandType: TrioRemoteControl.CommandType,
        success: Bool,
        message: String,
        ack: RemoteCommandAck? = nil,
        commandId: String? = nil,
        calibration: RemoteCalibrationStatus? = nil,
        smoothing: Bool? = nil,
        sensors: RemoteSensorSwapStatus? = nil
    ) async {
        let addresses = returnInfos.filter { !$0.deviceToken.isEmpty }
        guard !addresses.isEmpty else {
            debug(.remote, "Response notification skipped: no return info")
            return
        }

        let payload = NotificationPayload(
            aps: APSPayload(
                alert: Alert(
                    title: success ? "Command Successful" : "Command Failed",
                    body: message
                )
            ),
            commandStatus: success ? "success" : "failed",
            commandType: commandType.rawValue,
            timestamp: Date().timeIntervalSince1970,
            commandId: ack?.commandId ?? commandId,
            mealId: ack?.mealId,
            result: ack?.result.rawValue,
            calibration: calibration,
            smoothing: smoothing,
            sensors: sensors
        )

        for returnInfo in addresses {
            await sendPushNotification(
                payload: payload,
                to: returnInfo.deviceToken,
                using: returnInfo
            )
        }
    }

    private func sendPushNotification(
        payload: NotificationPayload,
        to deviceToken: String,
        using returnInfo: CommandPayload.ReturnNotificationInfo
    ) async {
        guard let jwt = APNSJWTManager.shared.getOrGenerateJWT(
            keyId: returnInfo.keyId,
            teamId: returnInfo.teamId,
            apnsKey: returnInfo.apnsKey
        ) else {
            return
        }

        let host = returnInfo.productionEnvironment ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(deviceToken)") else {
            warning(.remote, "Response notification skipped: invalid push URL")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue("0", forHTTPHeaderField: "apns-expiration")
        request.setValue(returnInfo.bundleId, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")

        do {
            let jsonData = try JSONEncoder().encode(payload)
            request.httpBody = jsonData

            let (_, response) = try await URLSession.shared.data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode == 200 {
                    debug(.remote, "Response notification sent")
                } else {
                    warning(.remote, "Response notification failed with HTTP \(httpResponse.statusCode)")
                }
            }
        } catch {
            warning(.remote, "Response notification failed", error: error)
        }
    }
}
