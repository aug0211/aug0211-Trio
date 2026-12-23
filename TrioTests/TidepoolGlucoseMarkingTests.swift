import CoreData
import Foundation
import LoopKit
import Testing

@testable import Trio

@Suite("Tidepool glucose marking", .serialized) struct TidepoolGlucoseMarkingTests {
    @Test("Uploaded samples find their stored readings, by id or by date") func findsUploadedReadings() async throws {
        let context = try await CoreDataStack.createForTests().newTaskContext()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = (0 ..< 3).map { _ in UUID() }

        let matched = try await context.perform {
            for (index, id) in ids.enumerated() {
                let reading = GlucoseStored(context: context)
                reading.id = id
                reading.date = base.addingTimeInterval(Double(index) * 300)
                reading.glucose = 100
                reading.isUploadedToTidepool = false
            }
            try context.save()

            func sample(_ id: String?, _ date: Date) -> StoredGlucoseSample {
                StoredGlucoseSample(
                    syncIdentifier: id,
                    startDate: date,
                    quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 100)
                )
            }
            let uploaded = [
                sample(ids[0].uuidString, base), // by id
                sample("not-a-uuid", base.addingTimeInterval(300)) // by date only
            ]
            let request: NSFetchRequest<GlucoseStored> = GlucoseStored.fetchRequest()
            request.predicate = BaseTidepoolManager.uploadedGlucosePredicate(for: uploaded)
            return try context.fetch(request).compactMap(\.id)
        }

        #expect(Set(matched) == Set([ids[0], ids[1]]))
    }
}
