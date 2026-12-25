import Foundation

struct EncryptedPushMessage: Decodable {
    let encryptedData: String

    enum CodingKeys: String, CodingKey {
        case encryptedData = "encrypted_data"
    }
}

struct CommandPayload: Decodable, Sendable {
    var user: String
    var commandType: TrioRemoteControl.CommandType
    var timestamp: TimeInterval
    var bolusAmount: Decimal?
    var target: Int?
    var duration: Int?
    var carbs: Int?
    var protein: Int?
    var fat: Int?
    var overrideName: String?
    var scheduledTime: TimeInterval?
    var commandId: String?
    var mealId: String?
    var profileName: String?
    var originalProfileName: String?
    var baseFingerprint: String?
    var profile: CompactTherapyProfile?
    var scheduledSwitches: [ScheduledProfileSwitch]?
    var returnNotification: ReturnNotificationInfo?
    /// The Apple Watch that sent the command, when a watch did: Trio replies to it as well as to
    /// `returnNotification`, so the watch learns the result even away from its iPhone.
    var watchReturnNotification: ReturnNotificationInfo?
    /// Newest Nightscout `_id` among the treatments the sender had fetched when it sent the command.
    var knownThroughId: String?
    /// `calibrate`: the finger-stick value, mg/dL.
    var calibrationGlucose: Decimal?
    /// `calibrate`: when the finger stick was measured (seconds since 1970). The send time when absent.
    var measuredAt: TimeInterval?
    /// `set_smoothing`: turn Smooth Glucose Value on (true) or off (false).
    var enabled: Bool?
    /// `swap_sensor`: the transmitter to loop from, by its ID or the end of it. With none given, the other one.
    var transmitter: String?

    /// Nightscout `id` of the meal root or of one of its carb equivalents.
    var mealHandle: UUID? {
        mealId.flatMap(UUID.init(uuidString:))
    }

    /// Where replies go: the sender's iPhone and the watch that sent the command, each once.
    var replyAddresses: [ReturnNotificationInfo] {
        var addresses: [ReturnNotificationInfo] = []
        for address in [returnNotification, watchReturnNotification].compactMap({ $0 })
            where !address.deviceToken.isEmpty && !addresses.contains(where: { $0.deviceToken == address.deviceToken })
        {
            addresses.append(address)
        }
        return addresses
    }

    struct ReturnNotificationInfo: Decodable, Sendable {
        let productionEnvironment: Bool
        let deviceToken: String
        let bundleId: String
        let teamId: String
        let keyId: String
        let apnsKey: String

        enum CodingKeys: String, CodingKey {
            case productionEnvironment = "production_environment"
            case deviceToken = "device_token"
            case bundleId = "bundle_id"
            case teamId = "team_id"
            case keyId = "key_id"
            case apnsKey = "apns_key"
        }
    }

    enum CodingKeys: String, CodingKey {
        case user
        case timestamp
        case target
        case duration
        case carbs
        case protein
        case fat
        case overrideName
        case commandType = "command_type"
        case bolusAmount = "bolus_amount"
        case scheduledTime = "scheduled_time"
        case commandId = "command_id"
        case mealId = "meal_id"
        case profileName = "profile_name"
        case originalProfileName = "original_profile_name"
        case baseFingerprint = "base_fingerprint"
        case profile
        case scheduledSwitches = "scheduled_switches"
        case returnNotification = "return_notification"
        case watchReturnNotification = "watch_return_notification"
        case knownThroughId = "known_through_id"
        case calibrationGlucose = "calibration_glucose"
        case measuredAt = "measured_at"
        case enabled
        case transmitter
    }

    func humanReadableDescription() -> String {
        var description = "User: \(user). Command Type: \(commandType.description). "

        if let override = overrideName {
            description += "Override Name: \(override). "
        }

        switch commandType {
        case .bolus:
            if let amount = bolusAmount {
                description += "Bolus Amount: \(amount) units."
            } else {
                description += "Bolus Amount: unknown."
            }
        case .tempTarget:
            let targetDesc = target != nil ? "\(target!) mg/dL" : "unknown target"
            let durationDesc = duration != nil ? "\(duration!) minutes" : "unknown duration"
            description += "Temp Target: \(targetDesc), Duration: \(durationDesc)."
        case .cancelTempTarget:
            description += "Cancel Temp Target command."
        case .meal:
            let carbsDesc = carbs != nil ? "\(carbs!)g carbs" : "unknown carbs"
            let fatDesc = fat != nil ? "\(fat!)g fat" : "unknown fat"
            let proteinDesc = protein != nil ? "\(protein!)g protein" : "unknown protein"
            description += "Meal with \(carbsDesc), \(fatDesc), \(proteinDesc)."
        case .deleteMeal:
            description += "Delete meal \(mealId ?? "unknown")."
        case .editMeal:
            let carbsDesc = carbs != nil ? "\(carbs!)g carbs" : "unknown carbs"
            let fatDesc = fat != nil ? "\(fat!)g fat" : "unknown fat"
            let proteinDesc = protein != nil ? "\(protein!)g protein" : "unknown protein"
            description += "Edit meal \(mealId ?? "unknown") to \(carbsDesc), \(fatDesc), \(proteinDesc)."
        case .startOverride:
            if let override = overrideName {
                description += "Start Override: \(override)."
            } else {
                description += "Start Override: unknown override name."
            }
        case .cancelOverride:
            description += "Cancel Override command."
        case .switchProfile:
            description += "Switch Profile command."
        case .saveProfile:
            description += "Save Profile command."
        case .deleteProfile:
            description += "Delete Profile command."
        case .saveScheduledSwitches:
            description += "Save Scheduled Switches command with \(scheduledSwitches?.count ?? 0) entries."
        case .calibrate:
            let value = calibrationGlucose.map { "\($0) mg/dL" } ?? "unknown value"
            let measured = measuredAt.map { " measured \(Date(timeIntervalSince1970: $0).formatted(.dateAndTime))" } ?? ""
            description += "CGM calibration: \(value)\(measured)."
        case .setSmoothing:
            let state = enabled.map { $0 ? "on" : "off" } ?? "unknown"
            description += "Turn glucose smoothing \(state)."
        case .swapSensor:
            description += transmitter.map { "Loop from the sensor on transmitter \($0)." } ?? "Loop from the other sensor."
        case .unknown:
            description += "Unknown command."
        }

        if let scheduledTime = scheduledTime {
            let date = Date(timeIntervalSince1970: scheduledTime)
            description += " Scheduled for: \(date.formatted(.dateAndTime))."
        }

        return description
    }
}

extension TrioRemoteControl {
    enum CommandType: String, CaseIterable, Codable {
        case bolus
        case tempTarget = "temp_target"
        case cancelTempTarget = "cancel_temp_target"
        case meal
        case startOverride = "start_override"
        case cancelOverride = "cancel_override"
        case deleteMeal = "delete_meal"
        case editMeal = "edit_meal"
        case switchProfile = "switch_profile"
        case saveProfile = "save_profile"
        case deleteProfile = "delete_profile"
        case saveScheduledSwitches = "save_scheduled_switches"
        case calibrate
        case setSmoothing = "set_smoothing"
        case swapSensor = "swap_sensor"
        /// Command types from newer senders decode to this case and are rejected with an ack.
        case unknown

        /// Every command type this build can execute.
        static var supported: [CommandType] { allCases.filter { $0 != .unknown } }

        init(from decoder: Decoder) throws {
            let rawValue = try decoder.singleValueContainer().decode(String.self)
            self = CommandType(rawValue: rawValue) ?? .unknown
        }

        var description: String {
            switch self {
            case .bolus:
                return "Bolus"
            case .tempTarget:
                return "Temporary Target"
            case .cancelTempTarget:
                return "Cancel Temporary Target"
            case .meal:
                return "Meal"
            case .startOverride:
                return "Start Override"
            case .cancelOverride:
                return "Cancel Override"
            case .deleteMeal:
                return "Delete Meal"
            case .editMeal:
                return "Edit Meal"
            case .switchProfile:
                return "Switch Profile"
            case .saveProfile:
                return "Save Profile"
            case .deleteProfile:
                return "Delete Profile"
            case .saveScheduledSwitches:
                return "Save Scheduled Switches"
            case .calibrate:
                return "CGM Calibration"
            case .setSmoothing:
                return "Glucose Smoothing"
            case .swapSensor:
                return "CGM Sensor Swap"
            case .unknown:
                return "Unknown"
            }
        }
    }
}
