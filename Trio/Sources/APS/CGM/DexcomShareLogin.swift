import Foundation
import LoopKit
import ShareClient

/// The Dexcom Share login that `DexcomShareFallback` uses to recover G6 readings Bluetooth missed.
///
/// Kept in the keychain under ShareClient's own entry (`DexcomShare2`), the one the earlier G6
/// plugin (CGMBLEKit) and Trio's Dexcom Share CGM option also use, so a login saved by either is
/// picked up. Deleting or re-adding the G6 transmitter does not touch it. Readable in the
/// background once the phone has been unlocked after a restart.
enum DexcomShareLogin {
    /// ShareClient's keychain label for the login.
    static let keychainLabel = "DexcomShare2"

    /// A server Dexcom Share runs on, with a name for the settings screen.
    struct Server: Identifiable, Hashable {
        let name: String
        let server: KnownShareServers
        var id: String { server.rawValue }
    }

    /// The servers Dexcom Share runs on.
    static let servers: [Server] = [
        Server(name: String(localized: "United States"), server: .US),
        Server(name: String(localized: "Outside the United States"), server: .Worldwide),
        Server(name: String(localized: "Japan and Asia-Pacific"), server: .APAC)
    ]

    /// The name of a saved login's server, or its address if it is not a known one.
    static func serverName(for url: URL) -> String {
        servers.first { $0.server.rawValue == url.absoluteString }?.name ?? url.absoluteString
    }

    /// The saved login, or nil when there is none.
    static func load() -> KeychainManager.InternetCredentials? {
        let keychain = KeychainManager()
        if let credentials = try? keychain.getInternetCredentials(label: keychainLabel) {
            return credentials
        }
        // Logins saved by older ShareClient versions were keyed by the US server's address
        if let legacyURL = URL(string: KnownShareServers.US.rawValue),
           let credentials = try? keychain.getInternetCredentials(url: legacyURL)
        {
            return credentials
        }
        return nil
    }

    /// Saves a login, replacing any saved one. Done the way ShareClient saves it: the older
    /// address-keyed entry is cleared first, then the login is stored under the label.
    static func save(username: String, password: String, server: KnownShareServers) throws {
        guard let url = URL(string: server.rawValue) else { return }
        let keychain = KeychainManager()
        if let legacyURL = URL(string: KnownShareServers.US.rawValue) {
            try keychain.replaceInternetCredentials(nil, forURL: legacyURL)
        }
        try keychain.replaceInternetCredentials(
            KeychainManager.InternetCredentials(username: username, password: password, url: url),
            forLabel: keychainLabel
        )
    }

    /// Removes the saved login.
    static func remove() throws {
        let keychain = KeychainManager()
        try keychain.replaceInternetCredentials(nil, forLabel: keychainLabel)
        if let legacyURL = URL(string: KnownShareServers.US.rawValue) {
            try keychain.replaceInternetCredentials(nil, forURL: legacyURL)
        }
    }

    /// Signs in to Dexcom Share and reads the newest reading, to check a login before it is saved.
    /// Gives the newest reading's date, or nil if Share has none in the last 30 minutes.
    /// `completion` is called on the main queue.
    static func verify(
        username: String,
        password: String,
        server: KnownShareServers,
        completion: @escaping (Result<Date?, Error>) -> Void
    ) {
        let client = ShareClient(username: username, password: password, shareServer: server.rawValue)
        client.fetchLast(6) { error, glucose in
            DispatchQueue.main.async {
                // Keep the client alive until its request finishes
                _ = client
                if let error = error {
                    completion(.failure(error))
                } else {
                    completion(.success(glucose?.map(\.startDate).max()))
                }
            }
        }
    }

    /// A plain-language explanation of a Share error, for the settings screen.
    static func describe(_ error: Error) -> String {
        guard let shareError = error as? ShareError else {
            return error.localizedDescription
        }
        switch shareError {
        case let .loginError(errorCode):
            if errorCode.contains("PasswordInvalid") || errorCode.contains("AccountNotFound") {
                return String(localized: "Dexcom Share did not accept this username and password.")
            }
            if errorCode.contains("MaxAttempts") {
                return String(
                    localized: "Too many sign-in attempts. Dexcom Share has locked the account for a while; try again later."
                )
            }
            return String(localized: "Dexcom Share refused the sign-in (\(errorCode)).")
        case .httpError:
            return String(localized: "Could not reach Dexcom Share. Check the internet connection and the server.")
        case .dataError,
             .dateError,
             .fetchError:
            return String(localized: "Signed in, but Dexcom Share's reply could not be read.")
        }
    }
}
