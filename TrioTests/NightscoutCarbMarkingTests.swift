import CoreData
import Foundation
import Testing

@testable import Trio

@Suite("Nightscout carb marking", .serialized) struct NightscoutCarbMarkingTests {
    @Test("Carb equivalents are found by their family's fpuID, meals by their own id") func marking() async throws {
        let context = try await CoreDataStack.createForTests().newTaskContext()
        let rootID = UUID()
        let fpuID = UUID()
        let equivalentIDs = [UUID(), UUID()]

        let (byMeal, byEquivalents) = try await context.perform {
            func entry(_ id: UUID, isFPU: Bool) {
                let carbs = CarbEntryStored(context: context)
                carbs.id = id
                carbs.fpuID = fpuID
                carbs.isFPU = isFPU
                carbs.carbs = 10
                carbs.date = Date()
                carbs.isUploadedToNS = false
            }
            entry(rootID, isFPU: false)
            equivalentIDs.forEach { entry($0, isFPU: true) }
            try context.save()

            func matches(_ predicate: NSPredicate) throws -> Set<UUID> {
                let request: NSFetchRequest<CarbEntryStored> = CarbEntryStored.fetchRequest()
                request.predicate = predicate
                return Set(try context.fetch(request).compactMap(\.id))
            }
            // The meal is uploaded under its own id; its equivalents under the family's fpuID.
            return try (
                matches(BaseNightscoutManager.uploadedCarbsPredicate(ids: [rootID.uuidString], carbEquivalents: false)),
                matches(BaseNightscoutManager.uploadedCarbsPredicate(
                    ids: [fpuID.uuidString, fpuID.uuidString],
                    carbEquivalents: true
                ))
            )
        }

        #expect(byMeal == [rootID])
        #expect(byEquivalents == Set(equivalentIDs))
    }
}
