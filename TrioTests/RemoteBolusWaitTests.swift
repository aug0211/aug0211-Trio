import Foundation
import Testing
@testable import Trio

@Suite("Remote bolus that waits for another bolus") struct RemoteBolusWaitTests {
    @Test("The bolus that was running is taken off the request") func runningIsTakenOff() {
        // 4.6 U asked for while an SMB of 0.1 U runs.
        #expect(RemoteBolusWait.remainder(requested: 4.6, running: 0.1, increment: 0.05) == 4.5)
        #expect(RemoteBolusWait.remainder(requested: 1, running: 0.15, increment: 0.05) == 0.85)
    }

    @Test("Never more than what is left, never less than nothing") func roundsDownAndStopsAtZero() {
        // 0.5 - 0.12 = 0.38: the pump's step below is 0.35.
        #expect(RemoteBolusWait.remainder(requested: 0.5, running: 0.12, increment: 0.05) == 0.35)
        #expect(RemoteBolusWait.remainder(requested: 0.5, running: 0.12, increment: 0.1) == 0.3)
        // 0.5 U asked for while an SMB of 0.55 U runs: it covers the request.
        #expect(RemoteBolusWait.remainder(requested: 0.5, running: 0.55, increment: 0.05) == 0)
        #expect(RemoteBolusWait.remainder(requested: 0.5, running: 0.5, increment: 0.05) == 0)
        #expect(RemoteBolusWait.remainder(requested: 0.5, running: 0.48, increment: 0.05) == 0)
        // No step known: what is left, as it is.
        #expect(RemoteBolusWait.remainder(requested: 0.5, running: 0.12, increment: 0) == 0.38)
    }

    @Test("The note says who asked, for how much, what ran, and what was delivered") func notes() {
        #expect(
            RemoteBolusWait.note(sender: "Dad", requested: 4.6, running: 0.1, runningIsAutomatic: true, delivered: 4.5)
                == "Remote bolus from Dad: 4.6 U requested. An SMB of 0.1 U was in progress and was taken off. Delivered 4.5 U after it finished."
        )
        #expect(
            RemoteBolusWait.note(sender: "Mom", requested: 0.5, running: 0.55, runningIsAutomatic: true, delivered: 0)
                == "Remote bolus from Mom: 0.5 U requested. An SMB of 0.55 U was in progress and covers the request. No bolus delivered."
        )
        #expect(
            RemoteBolusWait.note(sender: "Dad", requested: 2, running: 1, runningIsAutomatic: false, delivered: nil)
                == "Remote bolus from Dad: 2 U requested. A bolus of 1 U was in progress and the pump stayed busy for 90 seconds. No bolus delivered."
        )
    }

    @Test("A note is for the manual bolus that starts around when it was kept") func bolusEntryNote() {
        let notes = RemoteBolusNotes()
        let kept = Date(timeIntervalSince1970: 1_800_000_000)
        notes.keep("waited", at: kept)
        #expect(notes.note(forManualBolusAt: kept.addingTimeInterval(2), now: kept.addingTimeInterval(3)) == "waited")
        #expect(notes.note(forManualBolusAt: kept.addingTimeInterval(-5), now: kept.addingTimeInterval(3)) == "waited")
        // An earlier bolus, a much later one, and a note that has had its time.
        #expect(notes.note(forManualBolusAt: kept.addingTimeInterval(-60), now: kept.addingTimeInterval(3)) == nil)
        #expect(notes.note(forManualBolusAt: kept.addingTimeInterval(300), now: kept.addingTimeInterval(301)) == nil)
        #expect(notes.note(forManualBolusAt: kept.addingTimeInterval(2), now: kept.addingTimeInterval(16 * 60)) == nil)

        notes.remove("waited")
        #expect(notes.note(forManualBolusAt: kept.addingTimeInterval(2), now: kept.addingTimeInterval(3)) == nil)
    }
}
