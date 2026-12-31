import Foundation
import UIKit

extension Notification.Name {
    /// What Trio knows about its push token changed.
    static let pushTokenCheckDidChange = Notification.Name("PushTokenHealth.checkDidChange")
}

/// Keeps Trio's push token one that Apple accepts, and says so when it is not.
///
/// Three things, each time Trio comes to the foreground and with every glucose reading:
/// it asks iOS for the token again, so a token iOS replaced is picked up without a restart;
/// it sends itself a silent test push now and then, and Apple's answer says whether the token
/// works; and when Apple refuses the token it tells Nightscout, so a follower knows before sending
/// a command that will not arrive, and checks again every few minutes. The token can be dropped
/// for a new one by hand.
///
/// The test push is signed with the key a follower's command last carried for its reply, kept in
/// the keychain. Until a first command has arrived there is no key, and only the asking is done.
actor PushTokenHealth {
    static let shared = PushTokenHealth()

    /// The marker of the test push, which carries nothing else.
    static let pushMarker = "trio_push_check"

    private static let stateKey = "PushTokenHealth.check"
    private static let keychainKey = "PushTokenHealth.signingKey"

    /// What signs a push to Apple: the follower's key, of the team both apps are built for.
    private struct SigningKey: Codable, Equatable {
        let keyId: String
        let teamId: String
        let apnsKey: String
    }

    private struct Answer {
        let status: Int
        let reason: String?
    }

    private var isRunning = false

    /// The last known state, for the settings screen and the Nightscout profile.
    nonisolated static var stored: PushTokenCheck {
        guard let data = UserDefaults.standard.data(forKey: stateKey),
              let check = try? JSONDecoder().decode(PushTokenCheck.self, from: data)
        else { return PushTokenCheck() }
        return check
    }

    /// The verdict for Nightscout, only while it is about the token Trio holds now.
    nonisolated static var nightscoutStatus: (status: String, checkedAt: Date)? {
        let check = stored
        guard check.token == UserDefaults.standard.string(forKey: "deviceToken"),
              let status = check.nightscoutStatus, let checkedAt = check.checkedAt
        else { return nil }
        return (status, checkedAt)
    }

    private func save(_ check: PushTokenCheck) {
        guard check != Self.stored else { return }
        if let data = try? JSONEncoder().encode(check) {
            UserDefaults.standard.set(data, forKey: Self.stateKey)
        }
        Task { @MainActor in
            Foundation.NotificationCenter.default.post(name: .pushTokenCheckDidChange, object: nil)
        }
    }

    /// Keeps the key of an authenticated command, for the test pushes.
    nonisolated static func remember(_ address: CommandPayload.ReturnNotificationInfo?) {
        guard let address, !address.apnsKey.isEmpty, !address.keyId.isEmpty, !address.teamId.isEmpty,
              let keychain = TrioApp.resolver.resolve(Keychain.self)
        else { return }
        let key = SigningKey(keyId: address.keyId, teamId: address.teamId, apnsKey: address.apnsKey)
        let known: SigningKey? = keychain.getValue(SigningKey.self, forKey: keychainKey, defaultValue: nil, reportError: false)
        guard known != key else { return }
        keychain.setValue(key, forKey: keychainKey)
    }

    private nonisolated static var signingKey: SigningKey? {
        TrioApp.resolver.resolve(Keychain.self)?
            .getValue(SigningKey.self, forKey: keychainKey, defaultValue: nil, reportError: false)
    }

    /// Whether Trio can check its token: a follower's command has brought the key.
    nonisolated static var canCheck: Bool { signingKey != nil }

    /// Drops the token and asks iOS for another, whatever Apple last said about it: the one way an
    /// app has to ask for a new one. True when iOS then gave a different token.
    func requestNewToken() async -> Bool {
        let before = UserDefaults.standard.string(forKey: "deviceToken")
        info(.remote, "Push token: dropping the token and asking iOS for a new one")
        await MainActor.run { UIApplication.shared.unregisterForRemoteNotifications() }
        try? await Task.sleep(for: .seconds(2))
        await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
        // The answer comes through the app delegate, which stores and uploads a new token.
        for _ in 0 ..< 20 {
            try? await Task.sleep(for: .milliseconds(500))
            if UserDefaults.standard.string(forKey: "deviceToken") != before { break }
        }
        let changed = UserDefaults.standard.string(forKey: "deviceToken") != before
        info(.remote, changed ? "Push token: iOS gave a new token" : "Push token: iOS gave the same token again")
        return changed
    }

    /// Asks iOS for the token and checks it with Apple, each when it is due. `force` checks now.
    func tick(force: Bool = false) async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }

        // Trio is often woken in the background for a few seconds only.
        let background = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "Push Token Check")
        }
        defer {
            Task { @MainActor in UIApplication.shared.endBackgroundTask(background) }
        }

        let now = Date()
        var check = Self.stored
        let token = UserDefaults.standard.string(forKey: "deviceToken") ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        if !token.isEmpty {
            check.note(token: token, build: build, at: now)
        }

        if force || check.shouldAsk(at: now) {
            check.lastAskedAt = now
            await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
        }

        guard force || check.shouldCheck(token, at: now), !token.isEmpty, let key = Self.signingKey else {
            save(check)
            return
        }

        check.lastAttemptAt = now
        save(check)

        let production = UserDefaults.standard.bool(forKey: "isAPNSProduction")
        var answer = await sendTestPush(to: token, production: production, key: key)
        if let first = answer, PushTokenCheck.isWorthTheOtherEnvironment(status: first.status, reason: first.reason),
           let other = await sendTestPush(to: token, production: !production, key: key), other.status == 200
        {
            // The token is of the other environment: Nightscout is told the wrong one.
            warning(.remote, "Push token works on the \(!production ? "production" : "sandbox") environment, not the one Trio reported")
            UserDefaults.standard.set(!production, forKey: "isAPNSProduction")
            answer = other
            check.verdict = nil
        }

        guard let answer, let verdict = PushTokenCheck.verdict(status: answer.status, reason: answer.reason) else {
            if let answer {
                warning(.remote, "Push token check: Apple answered \(answer.status) \(answer.reason ?? ""), which says nothing about the token")
            }
            return
        }

        let previous = check.verdict
        check.verdict = verdict
        check.checkedAt = Date()
        check.reason = verdict == .rejected ? "\(answer.status) \(answer.reason ?? "")" : nil
        save(check)

        switch verdict {
        case .alive:
            if previous != .alive {
                info(.remote, "Push token check: Apple accepts this phone's push token")
            }
        case .rejected:
            // The token is not dropped here: a refused token has come back by itself within the
            // hour, and dropping it is untried. It is asked for more often, and checked again.
            if previous != .rejected {
                warning(
                    .remote,
                    "Push token check: Apple refuses this phone's push token (\(check.reason ?? "")). Remote commands cannot arrive."
                )
            }
        }

        if previous != verdict {
            // The profile carries the verdict to the followers.
            try? await TrioApp.resolver.resolve(NightscoutManager.self)?.uploadProfiles()
        }
    }

    /// A silent push to Trio itself. Apple answers for the token whether or not it delivers.
    private func sendTestPush(to token: String, production: Bool, key: SigningKey) async -> Answer? {
        guard let jwt = APNSJWTManager.shared.getOrGenerateJWT(keyId: key.keyId, teamId: key.teamId, apnsKey: key.apnsKey),
              let topic = Bundle.main.bundleIdentifier,
              let url = URL(string: "https://\(production ? "api.push.apple.com" : "api.sandbox.push.apple.com")/3/device/\(token)")
        else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("5", forHTTPHeaderField: "apns-priority")
        request.setValue("0", forHTTPHeaderField: "apns-expiration")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue("background", forHTTPHeaderField: "apns-push-type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "aps": ["content-available": 1],
            Self.pushMarker: 1
        ])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String
            return Answer(status: http.statusCode, reason: reason)
        } catch {
            debug(.remote, "Push token check could not reach Apple: \(error.localizedDescription)")
            return nil
        }
    }
}
