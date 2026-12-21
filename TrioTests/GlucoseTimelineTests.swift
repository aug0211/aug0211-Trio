import Foundation
import Testing

@testable import Trio

@Suite("Glucose timing log") struct GlucoseTimelineTests {
    @Test("Steps are logged as seconds after the reading, in order") func describe() {
        let reading = Date(timeIntervalSince1970: 1_800_000_000)
        let line = GlucoseTimeline.describe(readingDate: reading, steps: [
            .uploaded: reading.addingTimeInterval(3.9),
            .received: reading.addingTimeInterval(2.1),
            .saved: reading.addingTimeInterval(2.2)
        ])
        #expect(line.hasSuffix("received +2.1 s, saved +2.2 s, uploaded +3.9 s"))
    }

    @Test("Backfilled readings are not tracked") func ignoresBackfill() {
        let timeline = GlucoseTimeline()
        let now = Date()
        let old = now.addingTimeInterval(-10 * 60)
        timeline.received([old], now: now)
        timeline.mark(.saved, [old], now: now)
        // nothing tracked, so nothing to log or crash on
        timeline.uploaded([old], now: now)
    }
}

@Suite("Watch-readings check") struct WatchReadingsCheckTests {
    @Test("Only readings under 60 s old skip the check") func freshness() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func reading(_ age: TimeInterval) -> BloodGlucose {
            BloodGlucose(sgv: 100, date: 0, dateString: now.addingTimeInterval(-age))
        }
        #expect(BaseNightscoutManager.tooFreshForWatchUpload([reading(4)], now: now))
        #expect(!BaseNightscoutManager.tooFreshForWatchUpload([reading(4), reading(300)], now: now))
        #expect(!BaseNightscoutManager.tooFreshForWatchUpload([reading(60)], now: now))
    }
}
