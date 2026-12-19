import Foundation
import Testing
@testable import Trio

@Suite("Remote command notifications") struct RemoteCommandNotificationsTests {
    @Test("A remote-command push is recognized by its encrypted command") func recognizesRemoteCommand() {
        let userInfo: [AnyHashable: Any] = ["aps": ["alert": ["title": "Remote Command: Bolus"]], "encrypted_data": "abc"]
        #expect(RemoteCommandNotifications.isRemoteCommand(userInfo))
    }

    @Test("Trio's own alerts and other notifications are left alone") func leavesOtherNotificationsAlone() {
        let trioAlert: [AnyHashable: Any] = [
            AlertUserInfoKey.managerIdentifier.rawValue: "Trio",
            AlertUserInfoKey.alertIdentifier.rawValue: "glucose.low"
        ]
        #expect(!RemoteCommandNotifications.isRemoteCommand(trioAlert))
        #expect(!RemoteCommandNotifications.isRemoteCommand(["aps": ["alert": "Hello"]]))
    }
}
