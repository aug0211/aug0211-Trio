import Foundation
import HealthKit
import UIKit

extension TrioRemoteControl {
    func handleBolusCommand(_ payload: CommandPayload) async throws {
        guard let bolusAmount = payload.bolusAmount else {
            await logError("Command rejected: bolus amount is missing or invalid.", payload: payload)
            return
        }

        if let rejection = bolusLimitRejection(bolusAmount: bolusAmount) {
            await logError(rejection, payload: payload)
            return
        }

        if let rejection = try await treatmentGuardRejection(for: payload, bolusAmount: bolusAmount, checkCarbs: false) {
            await logError(rejection, payload: payload)
            return
        }

        await enactRemoteBolus(payload, bolusAmount: bolusAmount)
    }

    /// Max bolus and max IOB rejection message, or nil when the amount is within limits.
    func bolusLimitRejection(bolusAmount: Decimal) -> String? {
        switch bolusSafetyValidator.validateLimits(bolusAmount: bolusAmount) {
        case .allowed:
            return nil
        case let .rejected(reason):
            return reason.remoteCommandMessage(bolusAmount: bolusAmount)
        }
    }

    /// Hands the bolus to the pump. `carbsStored` tells the sender in a failure reply that the meal's carbs are stored.
    func enactRemoteBolus(_ payload: CommandPayload, bolusAmount requested: Decimal, carbsStored: Bool = false) async {
        var remaining = requested
        var waitNote: String?

        // The pump delivers another bolus: wait for it, and deliver what is left of the request. See `RemoteBolusWait`.
        if let running = await pumpBolusToWaitFor() {
            let unknownToSender = await isUnknownToSender(running, payload: payload)
            info(
                .remote,
                "Remote bolus of \(requested) U waits: \(running.isAutomatic ? "an SMB" : "a bolus") of \(running.units) U is in progress, \(unknownToSender ? "not seen" : "seen") by the sender"
            )
            await RemoteNotificationResponseManager.shared.sendResponseNotification(
                to: payload.replyAddresses,
                commandType: payload.commandType,
                success: true,
                message: "Waiting for the pump: \(RemoteBolusWait.format(running.units)) U is being delivered...",
                commandId: payload.commandId
            )

            // Counts against a second copy of this command while it waits.
            let waiting = RemoteTreatmentGuard.InFlightBolus(date: Date(), units: requested, syncIdentifier: nil)
            pendingRemoteBolus = waiting
            let pumpIsFree = await waitForPumpBolusToFinish()
            clearPendingRemoteBolus(waiting)

            func note(delivered: Decimal?) -> String {
                RemoteBolusWait.note(
                    sender: payload.user,
                    requested: requested,
                    running: running.units,
                    runningIsAutomatic: running.isAutomatic,
                    runningIsUnknownToSender: unknownToSender,
                    delivered: delivered
                )
            }
            let carbsNote = carbsStored ? "Carbs were stored. " : ""

            guard pumpIsFree else {
                let text = note(delivered: nil)
                await nightscoutManager.uploadNoteTreatment(note: text)
                await logError(carbsNote + text, payload: payload)
                return
            }

            remaining = RemoteBolusWait.remainder(
                requested: requested,
                running: running.units,
                runningIsUnknownToSender: unknownToSender,
                increment: settings.preferences.bolusIncrement
            )
            let text = note(delivered: remaining)

            guard remaining > 0 else {
                await nightscoutManager.uploadNoteTreatment(note: text)
                await logSuccess(carbsNote + text, payload: payload, customNotificationMessage: carbsNote + text)
                return
            }
            // IOB has changed by the bolus that was waited for.
            if let rejection = bolusLimitRejection(bolusAmount: remaining) {
                await nightscoutManager.uploadNoteTreatment(note: "\(text) Then: \(rejection)")
                await logError(carbsNote + rejection, payload: payload)
                return
            }
            waitNote = text
            // For the bolus entry in Nightscout, which is uploaded as soon as the pump takes the bolus.
            RemoteBolusNotes.shared.keep(text)
        }

        // Constants from here on: the reply to the pump's answer is made later, on another task.
        let bolusAmount = remaining
        let historyNote = waitNote

        debug(.remote, "Enacting remote bolus of \(bolusAmount) U")

        await RemoteNotificationResponseManager.shared.sendResponseNotification(
            to: payload.replyAddresses,
            commandType: payload.commandType,
            success: true,
            message: "Initiating bolus...",
            commandId: payload.commandId
        )

        let pending = RemoteTreatmentGuard.InFlightBolus(
            date: Date(),
            units: Self.pendingBolusUnits(
                requested: bolusAmount,
                roundToSupportedVolume: apsManager.pumpManager.map { pump in
                    { pump.roundToSupportedBolusVolume(units: $0) }
                }
            ),
            syncIdentifier: nil
        )
        pendingRemoteBolus = pending

        await apsManager
            .enactBolus(
                amount: Double(truncating: bolusAmount as NSNumber),
                isSMB: false
            ) { [weak self] (result: BolusEnactmentResult) in
                guard let self = self else { return }
                if !Self.keepsPendingRemoteBolus(after: result) {
                    self.clearPendingRemoteBolus(pending)
                }
                Task {
                    if result.isSuccess {
                        await self.logSuccess(
                            "Remote command processed successfully. \(payload.humanReadableDescription())"
                                + (historyNote.map { " \($0)" } ?? ""),
                            payload: payload,
                            customNotificationMessage: historyNote ?? "Bolus started"
                        )
                        // Its own line in the history, next to the note on the bolus entry.
                        if let historyNote {
                            await self.nightscoutManager.uploadNoteTreatment(note: historyNote)
                        }
                    } else {
                        if let historyNote {
                            RemoteBolusNotes.shared.remove(historyNote)
                        }
                        await self.logError(
                            Self.remoteBolusFailureMessage(for: result, carbsStored: carbsStored),
                            payload: payload
                        )
                    }
                }
            }
    }

    /// The bolus the pump delivers now, when a remote bolus has to wait for it. Nil when the pump is free, and when
    /// it says that it delivers but not what: the remote bolus is then refused by the pump's state, as before.
    private func pumpBolusToWaitFor() async -> RemoteTreatmentGuard.InFlightBolus? {
        guard apsManager.pumpManager?.status.pumpStatus.bolusing == true else { return nil }
        let deadline = Date().addingTimeInterval(RemoteBolusWait.doseTimeout)
        while true {
            if let running = pumpBolusInProgress() { return running }
            guard apsManager.pumpManager?.status.pumpStatus.bolusing == true, Date() < deadline else { return nil }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Whether the sender could not have known of `running`, by the rules of the treatment guard. When that cannot
    /// be worked out it counts as not known, which delivers less.
    private func isUnknownToSender(_ running: RemoteTreatmentGuard.InFlightBolus, payload: CommandPayload) async -> Bool {
        let objectIds = NightscoutObjectIdStore.shared.snapshot()
        let context = treatmentGuardContext(for: payload, objectIds: objectIds)
        guard let stored = try? await Self.fetchTreatmentGuardBoluses(
            since: context.lookbackStart,
            objectIds: objectIds,
            context: treatmentGuardStoreContext()
        ) else { return true }
        let boluses = RemoteTreatmentGuard.bolusCandidates(
            stored: stored,
            pumpBolusInProgress: running,
            pendingRemoteBolus: nil,
            now: context.now
        )
        return RemoteTreatmentGuard.unknownBoluses(boluses, context: context).contains { unknown in
            RemoteTreatmentGuard.isSameBolus(
                date: unknown.candidate.date,
                units: unknown.candidate.amount,
                as: running.date,
                units: running.units
            )
        }
    }

    /// Waits until the pump delivers no bolus, for `RemoteBolusWait.timeout` at most. The app is kept running for it.
    private func waitForPumpBolusToFinish() async -> Bool {
        var taskID: UIBackgroundTaskIdentifier = .invalid
        taskID = await UIApplication.shared.beginBackgroundTask(withName: "Remote bolus waits for the pump") {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        defer {
            let finished = taskID
            Task { @MainActor in
                if finished != .invalid { UIApplication.shared.endBackgroundTask(finished) }
            }
        }

        let deadline = Date().addingTimeInterval(RemoteBolusWait.timeout)
        var freeSince: Date?
        while Date() < deadline {
            if apsManager.pumpManager?.status.pumpStatus.bolusing == true {
                freeSince = nil
            } else if let since = freeSince {
                // Free for a moment, not just between two states of the same bolus.
                if Date().timeIntervalSince(since) >= 1 { return true }
            } else {
                freeSince = Date()
            }
            try? await Task.sleep(nanoseconds: UInt64(RemoteBolusWait.pollInterval * 500_000_000))
        }
        return false
    }

    /// The units the pump delivers for `requested`, rounded to the pump's supported bolus volume when a pump is set up.
    static func pendingBolusUnits(requested: Decimal, roundToSupportedVolume: ((Double) -> Double)?) -> Decimal {
        guard let roundToSupportedVolume = roundToSupportedVolume else { return requested }
        return NSNumber(value: roundToSupportedVolume(Double(truncating: requested as NSNumber))).decimalValue
    }

    static let uncertainDeliveryMessage = "Bolus may have been delivered. Check the history before sending another bolus."

    /// An enacted bolus, or one whose delivery is uncertain, stays pending until the dose history shows it.
    static func keepsPendingRemoteBolus(after result: BolusEnactmentResult) -> Bool {
        switch result {
        case .enacted,
             .uncertainDelivery:
            return true
        case .failed:
            return false
        }
    }

    /// The reply to the sender when the bolus was not confirmed by the pump.
    static func remoteBolusFailureMessage(for result: BolusEnactmentResult, carbsStored: Bool) -> String {
        switch result {
        case .uncertainDelivery:
            return carbsStored ? "Carbs were stored. " + uncertainDeliveryMessage : uncertainDeliveryMessage
        case let .failed(message, error):
            guard carbsStored else { return message }
            return "Carbs were stored, but the bolus failed: \(error?.localizedDescription ?? message)"
        case let .enacted(message):
            return message
        }
    }
}

private extension BolusSafetyRejection {
    func remoteCommandMessage(bolusAmount: Decimal) -> String {
        switch self {
        case let .exceedsMaxBolus(maxBolus):
            return "Command rejected: bolus amount (\(bolusAmount) units) exceeds the maximum allowed (\(maxBolus) units)."
        case .iobUnavailable:
            return "Command rejected: current IOB is not available."
        case let .exceedsMaxIOB(currentIOB, maxIOB):
            return "Command rejected: bolus amount (\(bolusAmount) units) would exceed max IOB (\(maxIOB) units). Current IOB: \(currentIOB.formattedIOB(locale: Locale(identifier: "en_US_POSIX"))) units."
        case .recentBolusWithinWindow:
            return "Command rejected: boluses totaling more than 20% of the requested amount have been delivered since the command was sent."
        }
    }
}
