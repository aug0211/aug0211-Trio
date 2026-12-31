import Foundation

struct NightscoutStatus: JSON {
    let device: String
    let openaps: OpenAPSStatus
    let pump: NSPumpStatus
    let uploader: Uploader
    var watchBattery: WatchBattery? = nil
}

struct WatchBattery: JSON {
    let battery: Int
    let isCharging: Bool
    let timestamp: Date
}

struct OpenAPSStatus: JSON {
    let iob: IOBEntry?
    let suggested: Determination?
    let enacted: Determination?
    let version: String
    let recommendedBolus: Decimal?
    /// Raw value, not the localized name: followers parse this.
    let dosingMode: String
    /// Smooth Glucose Value on or off: with it on, entries' `sgv` and `suggested.bg` are smoothed.
    var smoothGlucose: Bool? = nil
    /// The IOB projection whose first value is `iob`.
    var iobForecast: NightscoutIOBForecast? = nil
    /// The sensor Trio loops from and, when the CGM reads two, the second one. Left out for other CGMs.
    var cgmSensors: NightscoutCGMSensors? = nil
}

/// Which sensor Trio loops from, for a Dexcom G6 that Trio reads itself: the transmitter it reads, and the second
/// transmitter when two are read. In every device status, so followers can always say which sensor is in use,
/// offer the `swap_sensor` remote command, and say what it would do.
struct NightscoutCGMSensors: JSON, Equatable {
    /// How old the secondary's last reading may be for the secondary to take over.
    static let currentReadingAge: TimeInterval = 11 * 60

    /// Transmitter ID of the sensor Trio loops from.
    let active: String
    /// When it took over from the other sensor. Left out when it never did.
    var activeSince: Date?
    /// When its sensor session started, for the sensor's age: Nightscout's own sensor age follows the newest
    /// Sensor Start, which is the other sensor's after a change back. Left out with no session.
    var activeSessionStart: Date?
    /// Transmitter ID of the second sensor. Left out when Trio reads one sensor.
    var secondary: String?
    /// Whether the second sensor has a current reading. `swap_sensor` is refused without one.
    var secondaryReady: Bool
    /// The second sensor's last reading in mg/dL, as the sensor gave it, and when. Left out while it has none.
    var secondaryGlucose: Int?
    var secondaryDate: Date?

    /// This, as it is true at `now`: a reading that has grown old since is no longer current.
    func checked(at now: Date) -> NightscoutCGMSensors {
        guard let secondaryDate, now.timeIntervalSince(secondaryDate) < Self.currentReadingAge else {
            var checked = self
            checked.secondaryReady = false
            checked.secondaryGlucose = nil
            checked.secondaryDate = nil
            return checked
        }
        return self
    }

    private static let lock = NSLock()
    private static var stored: NightscoutCGMSensors?
    private static var unannounced = false

    /// What the CGM last said, kept in step by `PluginSource`. Nil for a CGM that is not a G6 Trio reads itself.
    static var current: NightscoutCGMSensors? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            stored = newValue
        }
    }

    /// Set when the sensor Trio loops from changed, until a device status has said so. The loop waits for the
    /// new sensor then and has no determination to upload for some minutes; the status goes up without one.
    static var hasUnannouncedChange: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return unannounced
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            unannounced = newValue
        }
    }
}

/// IOB and insulin activity every five minutes from `iob.time`, for the
/// insulin already delivered and the running temp basal until it ends.
struct NightscoutIOBForecast: JSON {
    let iob: [Decimal]
    /// U/min, like `IOBEntry.activity`.
    let activity: [Decimal]

    init(_ entries: [IOBEntry]) {
        iob = entries.map { $0.iob.rounded(toPlaces: 3) }
        activity = entries.map { $0.activity.rounded(toPlaces: 5) }
    }
}

struct NSPumpStatus: JSON {
    let clock: Date
    let battery: Battery?
    let reservoir: Decimal?
    let status: PumpStatus?
    let bolusIncrement: Decimal
}

struct Uploader: JSON {
    let batteryVoltage: Decimal?
    let battery: Int
    let isCharging: Bool?
}

struct NightscoutTimevalue: JSON {
    let time: String
    let value: Decimal
    let timeAsSeconds: Int?
}

struct ScheduledNightscoutProfile: JSON {
    let dia: Decimal
    let carbs_hr: Int
    let delay: Decimal
    let timezone: String
    let target_low: [NightscoutTimevalue]
    let target_high: [NightscoutTimevalue]
    let sens: [NightscoutTimevalue]
    let basal: [NightscoutTimevalue]
    let carbratio: [NightscoutTimevalue]
    let units: String
}

struct NightscoutProfileStore: JSON {
    let defaultProfile: String
    let startDate: Date
    let mills: Int
    let units: String
    let enteredBy: String
    let store: [String: ScheduledNightscoutProfile]
    let bundleIdentifier: String
    let deviceToken: String
    let isAPNSProduction: Bool
    let overridePresets: [NightscoutPresetOverride]?
    let teamID: String
    let expirationDate: Date?
    /// Remote command types this build accepts; followers hide unsupported actions.
    let remoteCommands: [String]?
    var profileEditLimits: NightscoutProfileEditLimits? = nil
    /// Default is named by its store key.
    var scheduledSwitches: [ScheduledProfileSwitch]? = nil
    var scheduledSwitchesFingerprint: String? = nil
    /// "ok" or "rejected": what Apple's push service last said about `deviceToken`. While it is
    /// "rejected", remote commands do not reach Trio.
    var pushTokenStatus: String? = nil
    var pushTokenCheckedAt: Date? = nil
}

/// The values a remote profile editor may offer, glucose in `units`.
struct NightscoutProfileEditLimits: JSON, Equatable {
    struct Limit: JSON, Equatable {
        let min: Decimal
        let max: Decimal
        let step: Decimal
    }

    let units: String
    let maxBasal: Decimal
    let basalRates: [Decimal]
    let basalMinimum: Decimal?
    let carbRatio: Limit
    let sensitivity: Limit
    let target: Limit
    let maxSegments: Int
    let segmentSeconds: Int

    init(units: GlucoseUnits, basalLimits: TherapyBasalLimits) {
        /// mmol/L bounds are the outermost 0.1 steps that convert back to whole mg/dL within the range.
        func glucoseLimit(_ range: TherapyProfileLimits.Range) -> Limit {
            guard units == .mmolL else { return Limit(min: range.min, max: range.max, step: range.step) }
            var min = range.min.asMmolL
            while min.asMgdL < range.min { min += 0.1 }
            var max = range.max.asMmolL
            while max.asMgdL > range.max { max -= 0.1 }
            return Limit(min: min, max: max, step: 0.1)
        }
        let rates = basalLimits.allowedRates.map { $0.rounded(toPlaces: 3) }
        self.units = units == .mmolL ? "mmol/L" : "mg/dL"
        maxBasal = basalLimits.maxBasal
        basalRates = rates
        basalMinimum = rates.first
        carbRatio = Limit(
            min: TherapyProfileLimits.carbRatio.min,
            max: TherapyProfileLimits.carbRatio.max,
            step: TherapyProfileLimits.carbRatio.step
        )
        sensitivity = glucoseLimit(TherapyProfileLimits.sensitivity)
        target = glucoseLimit(TherapyProfileLimits.target)
        maxSegments = TherapyProfileLimits.maxSegments
        segmentSeconds = TherapyProfileLimits.segmentSeconds
    }
}

extension ScheduledNightscoutProfile {
    /// Glucose values in `units`.
    init(profile: TrioTherapyProfile, units: GlucoseUnits, dia: Decimal, min5mCarbimpact: Decimal, timezone: String) {
        func timeValue(_ seconds: Int, _ value: Decimal) -> NightscoutTimevalue {
            NightscoutTimevalue(
                time: String(TrioTherapyProfile.startString(seconds: seconds).prefix(5)),
                value: value,
                timeAsSeconds: seconds
            )
        }
        var carbsHr: Decimal = 0
        if let isf = profile.sensitivity.first?.value, let cr = profile.carbRatio.first?.value, isf > 0, cr > 0 {
            carbsHr = min5mCarbimpact * 12 / isf * cr
            carbsHr = Decimal(round(Double(carbsHr) * 10.0)) / 10
        }
        self.init(
            dia: dia,
            carbs_hr: Int(carbsHr),
            delay: 0,
            timezone: timezone,
            target_low: profile.target.map { timeValue($0.seconds, $0.low.asUnit(units)) },
            target_high: profile.target.map { timeValue($0.seconds, $0.high.asUnit(units)) },
            sens: profile.sensitivity.map { timeValue($0.seconds, $0.value.asUnit(units)) },
            basal: profile.basal.map { timeValue($0.seconds, $0.value) },
            carbratio: profile.carbRatio.map { timeValue($0.seconds, $0.value) },
            units: units == .mmolL ? "mmol" : "mg/dl"
        )
    }

    /// One entry per profile, keyed by its store key.
    static func store(
        profiles: [TrioTherapyProfile],
        units: GlucoseUnits,
        dia: Decimal,
        min5mCarbimpact: Decimal,
        timezone: String
    ) -> [String: ScheduledNightscoutProfile] {
        Dictionary(uniqueKeysWithValues: profiles.map { profile in
            (
                profile.storeKey,
                ScheduledNightscoutProfile(
                    profile: profile,
                    units: units,
                    dia: dia,
                    min5mCarbimpact: min5mCarbimpact,
                    timezone: timezone
                )
            )
        })
    }
}

struct NightscoutPresetOverride: JSON {
    let name: String
    let duration: Decimal?
    let percentage: Double?
    let target: Decimal?
}
