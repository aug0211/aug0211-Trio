import Foundation

/// What Trio knows about its own push token: when it last asked iOS for it, and what Apple's push
/// service said when Trio last sent itself a test push. Remote commands reach Trio only on a token
/// Apple accepts, and Apple can retire a token while the app stays installed (seen after an
/// install over the top), so Trio checks instead of waiting for a follower's command to fail.
struct PushTokenCheck: Codable, Equatable {
    enum Verdict: String, Codable {
        /// Apple took a push for the token.
        case alive
        /// Apple refused the token: nothing sent to it arrives.
        case rejected
    }

    /// The token the verdict is about.
    var token: String?
    var verdict: Verdict?
    /// When Apple last gave the verdict.
    var checkedAt: Date?
    /// Apple's reason for a refusal.
    var reason: String?
    /// When Trio last asked iOS for its token.
    var lastAskedAt: Date?
    /// When Trio last tried to check, whether or not Apple answered.
    var lastAttemptAt: Date?
    /// A new token or a new build is watched closely from here: a token has worked right after an
    /// install and been refused within the hour.
    var watchSince: Date?
    /// The build the watch began for.
    var build: String?

    /// iOS is asked for the token this often while the app runs.
    static let askInterval: TimeInterval = 15 * 60
    /// And this often while Apple refuses the token it gave.
    static let askIntervalWhenRejected: TimeInterval = 2 * 60
    /// A token Apple accepted is checked again after this long.
    static let checkInterval: TimeInterval = 6 * 60 * 60
    /// A new token or build is checked this often for `watchPeriod`.
    static let checkIntervalWhileWatched: TimeInterval = 10 * 60
    static let watchPeriod: TimeInterval = 3 * 60 * 60
    /// A refused token, or a check Apple did not answer, is tried again after this long.
    static let retryInterval: TimeInterval = 5 * 60

    /// Whether to ask iOS for the token now.
    func shouldAsk(at now: Date) -> Bool {
        guard let lastAskedAt else { return true }
        let interval = verdict == .rejected ? Self.askIntervalWhenRejected : Self.askInterval
        return now.timeIntervalSince(lastAskedAt) >= interval || now < lastAskedAt
    }

    /// Whether to check `current` with Apple now.
    func shouldCheck(_ current: String, at now: Date) -> Bool {
        guard !current.isEmpty else { return false }
        if let lastAttemptAt, now >= lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < 60 {
            // Never more than once a minute, whatever else holds.
            return false
        }
        // A token Apple has said nothing about yet.
        guard token == current, let verdict, let checkedAt else {
            return since(lastAttemptAt, now) >= Self.retryInterval || token != current
        }
        let age = since(checkedAt, now)
        switch verdict {
        case .rejected:
            return since(lastAttemptAt, now) >= Self.retryInterval
        case .alive:
            if let watchSince, now >= watchSince, now.timeIntervalSince(watchSince) < Self.watchPeriod {
                return age >= Self.checkIntervalWhileWatched
            }
            return age >= Self.checkInterval
        }
    }

    private func since(_ date: Date?, _ now: Date) -> TimeInterval {
        guard let date, now >= date else { return .infinity }
        return now.timeIntervalSince(date)
    }

    /// A new token or a new build starts a watch, and what Apple said about the old token no longer counts.
    mutating func note(token current: String, build currentBuild: String, at now: Date) {
        if token != current {
            token = current
            verdict = nil
            checkedAt = nil
            reason = nil
            lastAttemptAt = nil
            watchSince = now
        }
        if build != currentBuild {
            build = currentBuild
            watchSince = now
        }
    }

    /// What an answer from Apple's push service says about the token. Nil when it says nothing about
    /// it: a refused key, a busy server, anything else.
    static func verdict(status: Int, reason: String?) -> Verdict? {
        switch status {
        case 200:
            return .alive
        case 410:
            return .rejected
        case 400 where reason == "BadDeviceToken" || reason == "DeviceTokenNotForTopic":
            return .rejected
        default:
            return nil
        }
    }

    /// A token of the other push environment is refused as a bad token, so that answer alone is
    /// worth a try on the other one before the token counts as refused.
    static func isWorthTheOtherEnvironment(status: Int, reason: String?) -> Bool {
        status == 400 && reason == "BadDeviceToken"
    }

    /// For Nightscout, so a follower can say that commands will not arrive before one is sent.
    var nightscoutStatus: String? {
        switch verdict {
        case .alive: "ok"
        case .rejected: "rejected"
        case nil: nil
        }
    }
}
