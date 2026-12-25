import Foundation
import Testing
@testable import Trio

/// After the CGM changes the sensor it reads for another, the step between the two is not a change in glucose.
@Suite("Determination: Glucose Deltas Across A Sensor Change") struct SensorSwitchDeltaTests {
    private let change = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(_ glucose: Int, minutes: Double) -> BloodGlucose {
        let date = change.addingTimeInterval(minutes * 60)
        return BloodGlucose(
            sgv: glucose,
            date: Decimal(date.timeIntervalSince1970 * 1000),
            dateString: date,
            glucose: glucose,
            type: "sgv"
        )
    }

    private func status(_ readings: [BloodGlucose], since change: Date?) throws -> GlucoseStatus {
        let current = GlucoseSensorSwitch.currentSensorReadings(readings, since: change) { $0.dateString }
        return try #require(try DeterminationGenerator.getGlucoseStatus(glucoseReadings: current))
    }

    /// The old sensor reads a flat 120. The new one reads 30 higher.
    private var flatThenStep: [BloodGlucose] {
        (1 ... 9).map { reading(120, minutes: -5 * Double($0) + 4) } + [reading(150, minutes: 4)]
    }

    @Test("Without the rule, the step between two sensors reads as a rise") func theStepIsARiseWithoutTheRule() throws {
        let unfiltered = try status(flatThenStep, since: nil)
        #expect(unfiltered.glucose == 150)
        #expect(unfiltered.delta == 30)
        #expect(unfiltered.shortAvgDelta > 0)
        #expect(unfiltered.longAvgDelta > 0)
    }

    @Test("The first reading of the new sensor has no delta") func firstReadingOfTheNewSensor() throws {
        let filtered = try status(flatThenStep, since: change)
        #expect(filtered.glucose == 150)
        #expect(filtered.delta == 0)
        #expect(filtered.shortAvgDelta == 0)
        #expect(filtered.longAvgDelta == 0)
    }

    @Test("The second reading gives the new sensor's own delta") func secondReadingOfTheNewSensor() throws {
        let readings = flatThenStep + [reading(153, minutes: 9)]
        let filtered = try status(readings, since: change)
        #expect(filtered.glucose == 153)
        #expect(filtered.delta == 3)
        #expect(filtered.shortAvgDelta == 3)
        #expect(filtered.longAvgDelta == 0)
    }

    @Test("Before the new sensor's first reading, the old sensor's deltas stand") func beforeTheFirstReading() throws {
        let old = (1 ... 9).map { reading(120 - 2 * $0, minutes: -5 * Double($0) + 4) }
        let filtered = try status(old, since: change)
        let unfiltered = try status(old, since: nil)
        #expect(filtered.delta == unfiltered.delta)
        #expect(filtered.shortAvgDelta == unfiltered.shortAvgDelta)
        #expect(filtered.longAvgDelta == unfiltered.longAvgDelta)
        #expect(filtered.delta == 2)
    }

    @Test("With no change of sensor, nothing changes") func noSensorChange() throws {
        // The kept date is nil in tests unless one sets it; the default argument reads it.
        let direct = try #require(try DeterminationGenerator.getGlucoseStatus(glucoseReadings: flatThenStep))
        let viaRule = try #require(
            try DeterminationGenerator.getGlucoseStatus(
                glucoseReadings: GlucoseSensorSwitch.currentSensorReadings(flatThenStep, since: nil) { $0.dateString }
            )
        )
        #expect(direct.delta == viaRule.delta)
        #expect(direct.shortAvgDelta == viaRule.shortAvgDelta)
        #expect(direct.longAvgDelta == viaRule.longAvgDelta)
    }
}
