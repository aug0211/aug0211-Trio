import Foundation
import UserNotifications

/// The visible part of a remote-command push. The sender gives each push a title so iOS treats it
/// as a visible notification and delivers it promptly; a purely silent push can be held back,
/// above all in Low Power Mode. Once Trio has the command the notification has done its job, so
/// Trio takes it out of Notification Center and the queue iOS shows on unlock, and shows no
/// banner for it while Trio is open.
enum RemoteCommandNotifications {
    /// Remote-command pushes carry the encrypted command under this key.
    static let payloadKey = "encrypted_data"

    static func isRemoteCommand(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[payloadKey] is String
    }

    /// Removes the remote-command notifications now and again a second later: a quick command can
    /// finish before iOS has added its notification to the delivered list. Awaited before the push's
    /// completion handler, which lets iOS suspend Trio.
    static func clearDeliveredAfterHandling(center: UNUserNotificationCenter = .current()) async {
        await removeDelivered(center: center)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        await removeDelivered(center: center)
    }

    private static func removeDelivered(center: UNUserNotificationCenter) async {
        let identifiers = await center.deliveredNotifications()
            .filter { isRemoteCommand($0.request.content.userInfo) }
            .map(\.request.identifier)
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        debug(.remote, "Removed \(identifiers.count) remote command notification(s)")
    }

    /// Removes every delivered remote-command notification.
    static func clearDelivered(center: UNUserNotificationCenter = .current()) {
        center.getDeliveredNotifications { delivered in
            let identifiers = delivered
                .filter { isRemoteCommand($0.request.content.userInfo) }
                .map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
            debug(.remote, "Removed \(identifiers.count) remote command notification(s)")
        }
    }
}
