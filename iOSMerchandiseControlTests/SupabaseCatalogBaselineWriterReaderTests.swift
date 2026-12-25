import XCTest
import SwiftData
@testable import iOSMerchandiseControl

@MainActor
final class SupabaseCatalogBaselineWriterReaderTests: XCTestCase {
    private static var retainedContainers: [ModelContainer] = []
    private static var retainedContexts: [ModelContext] = []

    func testSuccessfulCommitMakesLatestValidBaselineAvailable() throws {
        let context = try makeContext()
        let ownerID = UUID()
        let productID = UUID()
        let supplierID = UUID()
        let categoryID = UUID()
        try insertCatalog(
            context: context,
            productRemoteID: productID,
            supplierRemoteID: supplierID,
            categoryRemoteID: categoryID,
            productName: "Remote"
        )

        let result = try SupabaseCatalogBaselineWriter(now: clock()).commitLatestBaseline(
            context: context,
            ownerUserUUID: ownerID
        )
        let read = try SupabaseCatalogBaselineReader().readManualPushBaseline(
            context: context,
            ownerUserUUID: ownerID
        )

        XCTAssertEqual(result.productCount, 1)
        XCTAssertEqual(result.supplierCount, 1)
        XCTAssertEqual(result.categoryCount, 1)
        guard case .available(let snapshot) = read else {
            return XCTFail("Expected available baseline, got \(read)")
        }
        XCTAssertEqual(snapshot.runID, result.baselineRunID)
        XCTAssertEqual(
            snapshot.baseline.productFingerprintsByRemoteID[productID]?.canonicalString,
            try localProductFingerprint(context: context).canonicalString
        )
    }

    func testAcknowledgedProductProjectionIsSparseAndCannotChangeTheOriginalOrNextFullPull() throws {
        let context = try makeContext()
        let owner = UUID(), shop = UUID(), id = UUID()
        let time = clock()
        let writer = SupabaseCatalogBaselineWriter(now: time)
        let reader = SupabaseCatalogBaselineReader()
        try insertCatalog(context: context, productRemoteID: id, supplierRemoteID: UUID(), productName: "First")
        let product = try XCTUnwrap(try context.fetch(FetchDescriptor<Product>()).first)
        let initial = try writer.commitLatestBaseline(context: context, ownerUserUUID: owner)
        let first = try localProductFingerprint(context: context)
        func ack(_ cents: Double, _ instant: String, _ store: UUID) throws -> Bool {
            let row = RemoteInventoryProductRow(id: id, ownerUserID: owner, shopID: shop,
                barcode: "100", itemNumber: "SKU", productName: "First", secondProductName: nil,
                purchasePrice: 1, retailPrice: cents, supplierID: product.supplier?.remoteID,
                categoryID: nil, stockQuantity: 3, updatedAt: instant, deletedAt: nil)
            return try reader.stageProductAcknowledgement(row, owner: owner, shop: store, context: context)
        }
        let t1 = "2026-10-25T18:00:00.010Z", t2 = "2026-10-25T18:00:00.087Z"
        XCTAssertFalse(try ack(1650, t1, UUID()))
        XCTAssertTrue(try ack(1650, t1, shop))
        try context.save()
        XCTAssertTrue(try ack(1850, t2, shop))
        try context.save()
        XCTAssertTrue(try ack(1850, t2, shop))
        XCTAssertFalse(try ack(1650, t1, shop))
        XCTAssertFalse(try ack(1950, t2, shop))
        let reopened = ModelContext(context.container)
        let rows = try reopened.fetch(FetchDescriptor<SupabaseCatalogBaselineRecord>())
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.first { $0.baselineRunID == initial.baselineRunID && $0.remoteID == id }?
            .fingerprintCanonical, first.canonicalString)
        XCTAssertEqual(try reader.readManualPushBaseline(context: reopened, ownerUserUUID: UUID()), .accountMismatch)
        guard case .available(let read) = try reader.readManualPushBaseline(context: reopened, ownerUserUUID: owner)
        else { return XCTFail("Missing acknowledged baseline") }
        product.retailPrice = 1850
        XCTAssertEqual(read.baseline.productFingerprintsByRemoteID[id], try localProductFingerprint(context: context))
        XCTAssertEqual(read.baseline.remoteUpdatedAtByProductID[id], SupabaseRemoteDateParser.parse(t2))
        XCTAssertEqual(read.baseline.remoteProductIDsByBarcode["100"], id)
        XCTAssertEqual(read.baseline.supplierFingerprintsByRemoteID.count, 1)
        product.retailPrice = 2050
        try context.save()
        let replacement = try writer.commitLatestBaseline(context: context, ownerUserUUID: owner)
        guard case .available(let newer) = try reader.readManualPushBaseline(context: context, ownerUserUUID: owner)
        else { return XCTFail("Missing replacement baseline") }
        XCTAssertEqual(newer.runID, replacement.baselineRunID)
        XCTAssertEqual(newer.baseline.productFingerprintsByRemoteID[id], try localProductFingerprint(context: context))
    }

    func testProductProjectionRequiresValidBaseActiveMembershipAndSameBarcode() throws {
        let context = try makeContext()
        let owner = UUID(), shop = UUID(), id = UUID()
        let reader = SupabaseCatalogBaselineReader()
        let row = RemoteInventoryProductRow(id: id, ownerUserID: owner, shopID: shop,
            barcode: "100", itemNumber: "SKU", productName: "Current", secondProductName: nil,
            purchasePrice: 1, retailPrice: 3, supplierID: nil, categoryID: nil, stockQuantity: 3,
            updatedAt: "2026-12-25T00:00:00Z", deletedAt: nil)
        func ack() throws -> Bool {
            try reader.stageProductAcknowledgement(row, owner: owner, shop: shop, context: context)
        }
        XCTAssertFalse(try ack())
        try insertCatalog(context: context, productRemoteID: id, productName: "First")
        _ = try SupabaseCatalogBaselineWriter().commitLatestBaseline(context: context, ownerUserUUID: owner)
        let run = try XCTUnwrap(try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRun>()).first)
        let record = try XCTUnwrap(try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRecord>()).first)
        record.remoteDeletedAt = Date()
        XCTAssertFalse(try ack())
        record.remoteDeletedAt = nil
        record.barcodeCanonical = "101"
        XCTAssertFalse(try ack())
        record.barcodeCanonical = "100"
        run.status = SupabaseCatalogBaselineStatus.stale.rawValue
        XCTAssertFalse(try ack())
        run.status = SupabaseCatalogBaselineStatus.valid.rawValue
        XCTAssertTrue(try ack())
        try context.save()
        let change = try XCTUnwrap(try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRecord>())
            .first { $0.baselineRunID != run.baselineRunID })
        change.ownerUserUUID = UUID()
        try context.save()
        XCTAssertEqual(try reader.readManualPushBaseline(context: context, ownerUserUUID: owner), .incomplete)
    }

    func testFailedCommitDoesNotCreateLatestValidBaseline() throws {
        let context = try makeContext()
        let ownerID = UUID()
        let duplicatedRemoteID = UUID()
        context.insert(Product(barcode: "100", remoteID: duplicatedRemoteID, productName: "First"))
        context.insert(Product(barcode: "101", remoteID: duplicatedRemoteID, productName: "Second"))
        try context.save()

        XCTAssertThrowsError(
            try SupabaseCatalogBaselineWriter(now: clock()).commitLatestBaseline(
                context: context,
                ownerUserUUID: ownerID
            )
        )

        let read = try SupabaseCatalogBaselineReader().readManualPushBaseline(
            context: context,
            ownerUserUUID: ownerID
        )
        XCTAssertEqual(read, .incomplete)
    }

    func testPreviousValidRunRemainsSelectedWhenNewRunFails() throws {
        let context = try makeContext()
        let ownerID = UUID()
        let firstRemoteID = UUID()
        try insertCatalog(context: context, productRemoteID: firstRemoteID, productName: "First")
        let first = try SupabaseCatalogBaselineWriter(now: clock()).commitLatestBaseline(
            context: context,
            ownerUserUUID: ownerID
        )

        context.insert(Product(barcode: "duplicate", remoteID: firstRemoteID, productName: "Duplicate"))
        try context.save()
        XCTAssertThrowsError(
            try SupabaseCatalogBaselineWriter(now: clock()).commitLatestBaseline(
                context: context,
                ownerUserUUID: ownerID
            )
        )

        let read = try SupabaseCatalogBaselineReader().readManualPushBaseline(
            context: context,
            ownerUserUUID: ownerID
        )
        guard case .available(let snapshot) = read else {
            return XCTFail("Expected previous valid baseline, got \(read)")
        }
        XCTAssertEqual(snapshot.runID, first.baselineRunID)
    }

    func testBuildingAndPartialRejectedRunsAreIgnoredByReader() throws {
        let context = try makeContext()
        let ownerID = UUID()
        context.insert(SupabaseCatalogBaselineRun(ownerUserUUID: ownerID, status: .building))
        context.insert(SupabaseCatalogBaselineRun(ownerUserUUID: ownerID, status: .partialRejected))
        try context.save()

        let read = try SupabaseCatalogBaselineReader().readManualPushBaseline(
            context: context,
            ownerUserUUID: ownerID
        )
        XCTAssertEqual(read, .incomplete)
    }

    func testStaleStatusBlocksAsStaleSchema() throws {
        let context = try makeContext()
        let ownerID = UUID()
        context.insert(SupabaseCatalogBaselineRun(ownerUserUUID: ownerID, status: .stale))
        try context.save()

        let read = try SupabaseCatalogBaselineReader().readManualPushBaseline(
            context: context,
            ownerUserUUID: ownerID
        )

        XCTAssertEqual(read, .staleSchema)
    }

    func testTwoHistoricalRunsCanContainSameRemoteID() throws {
        let context = try makeContext()
        let ownerID = UUID()
        let remoteID = UUID()
        try insertCatalog(context: context, productRemoteID: remoteID, productName: "First")
        let first = try SupabaseCatalogBaselineWriter(now: clock()).commitLatestBaseline(
            context: context,
            ownerUserUUID: ownerID
        )

        let product = try XCTUnwrap(try context.fetch(FetchDescriptor<Product>()).first)
        product.productName = "Second"
        try context.save()
        let second = try SupabaseCatalogBaselineWriter(now: clock()).commitLatestBaseline(
            context: context,
            ownerUserUUID: ownerID
        )

        let records = try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRecord>())
            .filter { $0.entityType == SupabaseCatalogBaselineEntityType.product.rawValue && $0.remoteID == remoteID }
        XCTAssertEqual(records.count, 2)
        XCTAssertNotEqual(first.baselineRunID, second.baselineRunID)
    }

    func testLargeCommitWritesBaselineRecordsInBatches() throws {
        let context = try makeContext()
        let ownerID = UUID()
        let productCount = 1_200

        for index in 0..<productCount {
            context.insert(Product(
                barcode: "TASK108_BASELINE_\(index)",
                remoteID: UUID(),
                productName: "Baseline product \(index)"
            ))
        }
        try context.save()

        let result = try SupabaseCatalogBaselineWriter(
            now: clock(),
            recordBatchSize: 75
        ).commitLatestBaseline(
            context: context,
            ownerUserUUID: ownerID
        )

        XCTAssertEqual(result.productCount, productCount)
        let recordCount = try context.fetchCount(FetchDescriptor<SupabaseCatalogBaselineRecord>())
        XCTAssertEqual(recordCount, productCount)
        let read = try SupabaseCatalogBaselineReader().readManualPushBaseline(
            context: context,
            ownerUserUUID: ownerID
        )
        guard case .available(let snapshot) = read else {
            return XCTFail("Expected available baseline, got \(read)")
        }
        XCTAssertEqual(snapshot.baseline.productFingerprintsByRemoteID.count, productCount)
    }

    func testCommitterRepairsMissingBaselineFromFullyLinkedLocalCatalog() throws {
        let context = try makeContext()
        let ownerID = UUID()
        try insertCatalog(
            context: context,
            productRemoteID: UUID(),
            supplierRemoteID: UUID(),
            categoryRemoteID: UUID(),
            productName: "Remote"
        )

        let committed = try SupabaseManualSyncLocalApplyBaselineCommitter()
            .commitCurrentLocalCatalogIfNeeded(context: context, ownerUserID: ownerID)

        XCTAssertTrue(committed)
        guard case .available(let baseline) = try SupabaseCatalogBaselineReader()
            .readManualPushBaseline(context: context, ownerUserUUID: ownerID) else {
            return XCTFail("Expected repaired baseline")
        }
        XCTAssertEqual(baseline.baseline.productFingerprintsByRemoteID.count, 1)
        XCTAssertEqual(baseline.baseline.supplierFingerprintsByRemoteID.count, 1)
        XCTAssertEqual(baseline.baseline.categoryFingerprintsByRemoteID.count, 1)
    }

    func testCommitterDoesNotRepairBaselineWhenCatalogHasUnlinkedRows() throws {
        let context = try makeContext()
        let ownerID = UUID()
        context.insert(Product(barcode: "TASK108_UNLINKED", remoteID: nil, productName: "Local only"))
        try context.save()

        let committed = try SupabaseManualSyncLocalApplyBaselineCommitter()
            .commitCurrentLocalCatalogIfNeeded(context: context, ownerUserID: ownerID)

        XCTAssertFalse(committed)
        XCTAssertEqual(
            try SupabaseCatalogBaselineReader().readManualPushBaseline(context: context, ownerUserUUID: ownerID),
            .missing
        )
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([
            Product.self,
            Supplier.self,
            ProductCategory.self,
            ProductPrice.self,
            HistoryEntry.self,
            SupabaseCatalogBaselineRun.self,
            SupabaseCatalogBaselineRecord.self
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        Self.retainedContainers.append(container)
        let context = ModelContext(container)
        Self.retainedContexts.append(context)
        return context
    }

    private func insertCatalog(
        context: ModelContext,
        productRemoteID: UUID,
        supplierRemoteID: UUID? = nil,
        categoryRemoteID: UUID? = nil,
        productName: String
    ) throws {
        let supplier = supplierRemoteID.map { Supplier(name: "Acme", remoteID: $0) }
        let category = categoryRemoteID.map { ProductCategory(name: "Shelf", remoteID: $0) }
        if let supplier {
            context.insert(supplier)
        }
        if let category {
            context.insert(category)
        }
        context.insert(Product(
            barcode: "100",
            remoteID: productRemoteID,
            itemNumber: "SKU",
            productName: productName,
            purchasePrice: 1,
            retailPrice: 2,
            stockQuantity: 3,
            supplier: supplier,
            category: category
        ))
        try context.save()
    }

    private func localProductFingerprint(context: ModelContext) throws -> ManualPushFingerprint {
        let product = try XCTUnwrap(try context.fetch(FetchDescriptor<Product>()).first)
        return ManualPushFingerprintNormalizer.product(
            barcode: product.barcode,
            itemNumber: product.itemNumber,
            productName: product.productName,
            secondProductName: product.secondProductName,
            purchasePrice: product.purchasePrice,
            retailPrice: product.retailPrice,
            stockQuantity: product.stockQuantity,
            supplierRemoteID: product.supplier?.remoteID,
            categoryRemoteID: product.category?.remoteID
        )
    }

    private func clock() -> () -> Date {
        var offset: TimeInterval = 0
        return {
            offset += 1
            return Date(timeIntervalSince1970: 1_778_200_000 + offset)
        }
    }
}
