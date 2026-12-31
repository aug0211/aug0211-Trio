import Foundation
import Testing
@testable import Trio

@Suite("Trio's check of its own push token") struct PushTokenCheckTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Apple's answers") func verdicts() {
        #expect(PushTokenCheck.verdict(status: 200, reason: nil) == .alive)
        #expect(PushTokenCheck.verdict(status: 410, reason: "Unregistered") == .rejected)
        #expect(PushTokenCheck.verdict(status: 400, reason: "BadDeviceToken") == .rejected)
        #expect(PushTokenCheck.verdict(status: 400, reason: "DeviceTokenNotForTopic") == .rejected)
        // Nothing about the token: a refused key, a busy server, a malformed push.
        #expect(PushTokenCheck.verdict(status: 403, reason: "InvalidProviderToken") == nil)
        #expect(PushTokenCheck.verdict(status: 400, reason: "BadTopic") == nil)
        #expect(PushTokenCheck.verdict(status: 429, reason: "TooManyRequests") == nil)
        #expect(PushTokenCheck.verdict(status: 503, reason: nil) == nil)
        #expect(PushTokenCheck.isWorthTheOtherEnvironment(status: 400, reason: "BadDeviceToken"))
        #expect(!PushTokenCheck.isWorthTheOtherEnvironment(status: 410, reason: "Unregistered"))
    }

    @Test("A token Apple has said nothing about is checked at once") func newTokenIsChecked() {
        var check = PushTokenCheck()
        #expect(!check.shouldCheck("", at: start))
        #expect(check.shouldCheck("aa", at: start))
        check.note(token: "aa", build: "1", at: start)
        #expect(check.shouldCheck("aa", at: start))
        #expect(check.watchSince == start)
    }

    @Test("A token that worked after an install is watched: it was refused within the hour") func watched() {
        var check = PushTokenCheck()
        check.note(token: "aa", build: "1", at: start)
        check.verdict = .alive
        check.checkedAt = start
        check.lastAttemptAt = start
        #expect(!check.shouldCheck("aa", at: start.addingTimeInterval(9 * 60)))
        #expect(check.shouldCheck("aa", at: start.addingTimeInterval(10 * 60)))

        // After the watch, a few times a day.
        let later = start.addingTimeInterval(4 * 3600)
        check.checkedAt = later
        check.lastAttemptAt = later
        #expect(!check.shouldCheck("aa", at: later.addingTimeInterval(3600)))
        #expect(check.shouldCheck("aa", at: later.addingTimeInterval(6 * 3600)))
    }

    @Test("A new build of the same token starts the watch again") func newBuild() {
        var check = PushTokenCheck()
        check.note(token: "aa", build: "1", at: start)
        check.verdict = .alive
        check.checkedAt = start.addingTimeInterval(4 * 3600)
        check.lastAttemptAt = check.checkedAt
        let install = start.addingTimeInterval(5 * 3600)
        check.note(token: "aa", build: "2", at: install)
        #expect(check.verdict == .alive)
        #expect(check.watchSince == install)
        #expect(check.shouldCheck("aa", at: install))
    }

    @Test("A refused token is tried again, and asked for more often") func rejected() {
        var check = PushTokenCheck()
        check.note(token: "aa", build: "1", at: start)
        check.verdict = .rejected
        check.checkedAt = start
        check.lastAttemptAt = start
        check.lastAskedAt = start
        #expect(!check.shouldCheck("aa", at: start.addingTimeInterval(4 * 60)))
        #expect(check.shouldCheck("aa", at: start.addingTimeInterval(5 * 60)))
        #expect(!check.shouldAsk(at: start.addingTimeInterval(60)))
        #expect(check.shouldAsk(at: start.addingTimeInterval(2 * 60)))
        #expect(check.nightscoutStatus == "rejected")

        // The token iOS gives next is one Apple has said nothing about.
        check.note(token: "bb", build: "1", at: start.addingTimeInterval(180))
        #expect(check.verdict == nil)
        #expect(check.nightscoutStatus == nil)
        #expect(check.shouldCheck("bb", at: start.addingTimeInterval(180)))
    }

    @Test("A check Apple did not answer is tried again, but not every minute") func unanswered() {
        var check = PushTokenCheck()
        check.note(token: "aa", build: "1", at: start)
        check.lastAttemptAt = start
        #expect(!check.shouldCheck("aa", at: start.addingTimeInterval(30)))
        #expect(!check.shouldCheck("aa", at: start.addingTimeInterval(4 * 60)))
        #expect(check.shouldCheck("aa", at: start.addingTimeInterval(5 * 60)))
    }

    @Test("iOS is asked for the token every quarter of an hour") func asking() {
        var check = PushTokenCheck()
        #expect(check.shouldAsk(at: start))
        check.lastAskedAt = start
        #expect(!check.shouldAsk(at: start.addingTimeInterval(14 * 60)))
        #expect(check.shouldAsk(at: start.addingTimeInterval(15 * 60)))
        // The clock was set back.
        #expect(check.shouldAsk(at: start.addingTimeInterval(-60)))
    }
}
