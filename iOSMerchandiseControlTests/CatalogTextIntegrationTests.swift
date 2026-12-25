import SwiftData
import XCTest
@testable import iOSMerchandiseControl

@MainActor
final class CatalogTextIntegrationTests: XCTestCase {
    private static var retainedContainers: [ModelContainer] = []

    func testFastScrollCanSkipTheFifthRowWithoutSkippingOrDuplicatingPages() {
        var window = CatalogWindow()
        for page in 1...50 {
            let shown = window
            let rows = Array(shown.offset..<(shown.offset + shown.limit))
            XCTAssertEqual(rows.last, page * CatalogWindow.step - 1)
            XCTAssertLessThanOrEqual(rows.count, CatalogWindow.maximum)
            XCTAssertFalse(CatalogWindow.approachesEnd(rows[rows.count - 6], in: rows, by: \.self))
            // The first appearance may be any one of the last five rows.
            let first = rows[rows.count - 1 - page % 5]
            for id in [first] + Array(rows.suffix(5).reversed()) {
                if CatalogWindow.approachesEnd(id, in: rows, by: \.self), shown == window {
                    window.forward()
                }
            }
            XCTAssertEqual(window.offset + window.limit, (page + 1) * CatalogWindow.step)
        }
    }

    func testQuotedCSVMultilineReachesPreviewAsCanonicalTextWithWarning() throws {
        let csv = """
        barcode;productName;retailPrice;supplier;category
        TASK140_CSV_1;"Prodotto
        \tDemo";12,50;" Fornitore\u{00A0}Uno ";"Categoria
        Uno"
        """
        let rows = try CatalogCSVParser.parse(csv)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[1][1], "Prodotto\n\tDemo")

        let analysis = ProductImportCore.analyzeImport(
            header: rows[0],
            dataRows: [rows[1]],
            existingProductsByBarcode: [:]
        )

        XCTAssertTrue(analysis.errors.isEmpty)
        let draft = try XCTUnwrap(analysis.newProducts.first)
        XCTAssertEqual(draft.productName, "Prodotto Demo")
        XCTAssertEqual(draft.supplierName, "Fornitore Uno")
        XCTAssertEqual(draft.categoryName, "Categoria Uno")
        XCTAssertEqual(analysis.normalizationWarnings.count, 1)
        XCTAssertEqual(analysis.normalizationWarnings[0].affectedFieldCount, 3)
    }

    func testCSVParserPreservesEscapedQuoteAndRejectsUnclosedQuote() throws {
        let rows = try CatalogCSVParser.parse(
            "barcode;productName\r\nTASK140_CSV_2;\"Nome \"\"QA\"\"\"\r\n"
        )
        XCTAssertEqual(rows, [
            ["barcode", "productName"],
            ["TASK140_CSV_2", "Nome \"QA\""]
        ])
        XCTAssertThrowsError(
            try CatalogCSVParser.parse("barcode;productName\nX;\"not closed")
        ) { error in
            XCTAssertEqual(error as? CatalogCSVParserError, .unclosedQuote)
        }
    }

    func testImportRejectsProhibitedTextWithoutExposingRawInvisibleValue() throws {
        let analysis = ProductImportCore.analyzeImport(
            header: ["barcode", "productName", "retailPrice"],
            dataRows: [["TASK140_BAD_1", "Bad\u{200B}Name", "10"]],
            existingProductsByBarcode: [:]
        )

        XCTAssertTrue(analysis.newProducts.isEmpty)
        let error = try XCTUnwrap(analysis.errors.first)
        XCTAssertTrue(error.blocksApply)
        XCTAssertTrue(
            error.reasonKeys.contains(
                CatalogTextRejectionReason.prohibitedZeroWidth.localizationKey
            )
        )
        XCTAssertEqual(
            error.rowContent[AndroidImportKey.productName],
            "[catalog-text:prohibited_zero_width]"
        )
        XCTAssertFalse(error.rowContent.values.joined().contains("\u{200B}"))
    }

    func testStrictBarcodeCollisionAfterTrimBlocksApply() throws {
        let analysis = ProductImportCore.analyzeImport(
            header: ["barcode", "productName", "retailPrice"],
            dataRows: [
                [" TASK140_COLLISION ", "Primo", "10"],
                ["TASK140_COLLISION", "Secondo", "11"]
            ],
            existingProductsByBarcode: [:]
        )

        XCTAssertTrue(analysis.newProducts.isEmpty)
        XCTAssertTrue(analysis.errors.contains {
            $0.blocksApply
                && $0.reasonKeys.contains(
                    CatalogTextRejectionReason
                        .identityCollisionAfterTrim.localizationKey
                )
        })
    }

    func testFinalPersistenceBoundaryCanonicalizesBeforePendingFingerprint() throws {
        let context = try makeContext()
        let supplier = Supplier(name: " Fornitore\nUno ")
        let category = ProductCategory(name: " Categoria\tUno ")
        let product = Product(
            barcode: " TASK140_OUTBOX ",
            itemNumber: " ITEM-1 ",
            productName: " Caffe\u{0301}\nDemo ",
            secondProductName: " Secondo\tNome ",
            supplier: supplier,
            category: category
        )
        context.insert(supplier)
        context.insert(category)
        context.insert(product)

        let accumulator = LocalPendingChangeAccumulator(context: context)
        try accumulator.recordProductChange(
            product: product,
            operation: .create,
            origin: .manualCatalogSave,
            changedFields: ["barcode", "productName", "supplier", "category"]
        )
        try accumulator.recordSupplierChange(
            supplier: supplier,
            operation: .create,
            origin: .manualCatalogSave
        )
        try accumulator.recordCategoryChange(
            category: category,
            operation: .create,
            origin: .manualCatalogSave
        )
        try context.save()

        XCTAssertEqual(product.barcode, "TASK140_OUTBOX")
        XCTAssertEqual(product.itemNumber, "ITEM-1")
        XCTAssertEqual(product.productName, "Caffé Demo")
        XCTAssertEqual(product.secondProductName, "Secondo Nome")
        XCTAssertEqual(supplier.name, "Fornitore Uno")
        XCTAssertEqual(category.name, "Categoria Uno")

        let pending = try XCTUnwrap(
            context.fetch(FetchDescriptor<LocalPendingChange>()).first {
                $0.entityKind == .product
            }
        )
        XCTAssertEqual(
            pending.intendedFingerprintHash,
            LocalPendingChangeLogicalKey.productFingerprintHash(product)
        )
    }

    func testTextOnlyImportUpdateDoesNotCreatePriceHistory() throws {
        let context = try makeContext()
        let product = Product(
            barcode: "TASK140_TEXT_ONLY",
            productName: "Nome vecchio",
            purchasePrice: 5,
            retailPrice: 10
        )
        context.insert(product)
        let resolver = try ProductImportNamedEntityResolver(context: context)
        let old = ProductDraft(
            barcode: product.barcode,
            productName: product.productName,
            purchasePrice: product.purchasePrice,
            retailPrice: product.retailPrice
        )
        let new = ProductDraft(
            barcode: product.barcode,
            productName: " Nome\nnuovo ",
            purchasePrice: product.purchasePrice,
            retailPrice: product.retailPrice
        )
        let update = ProductUpdateDraft(
            barcode: product.barcode,
            old: old,
            new: new,
            changedFields: [.productName]
        )

        let created = try ProductImportCore.applyUpdate(
            update,
            to: product,
            in: context,
            resolver: resolver,
            recordPriceHistory: true
        )
        try context.save()

        XCTAssertEqual(product.productName, "Nome nuovo")
        XCTAssertTrue(created.isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ProductPrice>()).isEmpty)
    }

    func testExistingDirtyPendingRepairKeepsSameOutboxAndCanonicalFingerprint() throws {
        let context = try makeContext()
        let owner = UUID()
        let product = Product(
            barcode: " TASK140_DIRTY ",
            itemNumber: " ITEM-DIRTY ",
            productName: " Nome\nDirty "
        )
        context.insert(product)
        let changeID = UUID()
        let idempotencyKey = UUID().uuidString.lowercased()
        let change = LocalPendingChange(
            changeID: changeID,
            ownerUserID: owner,
            storeId: LocalStoreIdentity.anonymous.storeId,
            localStoreId: LocalStoreIdentity.anonymous.localStoreId,
            idempotencyKey: idempotencyKey,
            entityKind: .product,
            operation: .update,
            origin: .manualCatalogSave,
            logicalKey: LocalPendingChangeLogicalKey.product(
                remoteID: nil,
                barcode: product.barcode
            ),
            changedFields: ["productName"],
            intendedFingerprintHash:
                LocalPendingChangeLogicalKey.productFingerprintHash(product)
        )
        context.insert(change)
        try context.save()

        let result = try CatalogTextPendingRepair.repair(
            context: context,
            ownerUserID: owner,
            storeIdentity: .anonymous
        )

        XCTAssertEqual(result.repairedProducts, 1)
        XCTAssertEqual(product.barcode, "TASK140_DIRTY")
        XCTAssertEqual(product.itemNumber, "ITEM-DIRTY")
        XCTAssertEqual(product.productName, "Nome Dirty")
        let changes = try context.fetch(FetchDescriptor<LocalPendingChange>())
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes[0].changeID, changeID.uuidString.lowercased())
        XCTAssertEqual(changes[0].idempotencyKey, idempotencyKey)
        XCTAssertEqual(changes[0].status, .pending)
        XCTAssertTrue(changes[0].changedFields.contains("barcode"))
        XCTAssertTrue(changes[0].changedFields.contains("itemnumber"))
        XCTAssertEqual(
            changes[0].intendedFingerprintHash,
            LocalPendingChangeLogicalKey.productFingerprintHash(product)
        )
    }

    func testCanonicalPersistenceBoundaryLeavesSavedModelsCleanAndScalarExact() throws {
        let context = try makeContext()
        let supplier = Supplier(name: "Fornitore Caf\u{00E9}")
        let category = ProductCategory(name: "Categoria Caf\u{00E9}")
        let product = Product(
            barcode: "TASK146-CLEAN-e\u{0301}",
            itemNumber: "ITEM-e\u{0301}",
            productName: "Caf\u{00E9}",
            secondProductName: "Secondo Caf\u{00E9}",
            supplier: supplier,
            category: category
        )
        let nilProduct = Product(barcode: "TASK146-CLEAN-NILS")
        context.insert(supplier)
        context.insert(category)
        context.insert(product)
        context.insert(nilProduct)
        try context.save()
        let supplierScalars = Array(supplier.name.unicodeScalars)
        let categoryScalars = Array(category.name.unicodeScalars)
        let barcodeScalars = Array(product.barcode.unicodeScalars)
        let itemNumberScalars = product.itemNumber.map { Array($0.unicodeScalars) }
        let productNameScalars = product.productName.map { Array($0.unicodeScalars) }
        let secondNameScalars = product.secondProductName.map { Array($0.unicodeScalars) }
        XCTAssertFalse(context.hasChanges)

        try CatalogTextPersistenceBoundary.canonicalize(supplier)
        XCTAssertFalse(context.hasChanges)
        try CatalogTextPersistenceBoundary.canonicalize(category)
        XCTAssertFalse(context.hasChanges)
        try CatalogTextPersistenceBoundary.canonicalize(product)
        XCTAssertFalse(context.hasChanges)
        try CatalogTextPersistenceBoundary.canonicalize(nilProduct)
        XCTAssertFalse(context.hasChanges)

        XCTAssertEqual(Array(supplier.name.unicodeScalars), supplierScalars)
        XCTAssertEqual(Array(category.name.unicodeScalars), categoryScalars)
        XCTAssertEqual(Array(product.barcode.unicodeScalars), barcodeScalars)
        let composed = Product(barcode: "TASK146-CLEAN-\u{00E9}")
        XCTAssertEqual(product.barcode, composed.barcode)
        XCTAssertNotEqual(product.databaseRowID, composed.databaseRowID)
        XCTAssertEqual(product.databaseRowID, Data("TASK146-CLEAN-e\u{0301}".utf8))
        XCTAssertEqual(product.itemNumber.map { Array($0.unicodeScalars) }, itemNumberScalars)
        XCTAssertEqual(product.productName.map { Array($0.unicodeScalars) }, productNameScalars)
        XCTAssertEqual(product.secondProductName.map { Array($0.unicodeScalars) }, secondNameScalars)
        XCTAssertNil(nilProduct.itemNumber)
        XCTAssertNil(nilProduct.productName)
        XCTAssertNil(nilProduct.secondProductName)
        XCTAssertTrue(product.supplier === supplier)
        XCTAssertTrue(product.category === category)
    }

    func testPendingNFDDisplayRepairPersistsScalarsAndSecondPassLeavesContextClean() throws {
        let context = try makeContext()
        let owner = UUID()
        let barcode = "TASK146-NFD-ONLY"
        let nfd = "Cafe\u{0301}"
        let nfc = "Caf\u{00E9}"
        let product = Product(barcode: barcode, productName: nfd)
        let changeID = UUID()
        let idempotencyKey = UUID().uuidString.lowercased()
        let change = LocalPendingChange(
            changeID: changeID,
            ownerUserID: owner,
            storeId: LocalStoreIdentity.anonymous.storeId,
            localStoreId: LocalStoreIdentity.anonymous.localStoreId,
            idempotencyKey: idempotencyKey,
            entityKind: .product,
            operation: .update,
            origin: .manualCatalogSave,
            logicalKey: LocalPendingChangeLogicalKey.product(remoteID: nil, barcode: barcode),
            changedFields: ["productName"],
            intendedFingerprintHash: LocalPendingChangeLogicalKey.productFingerprintHash(product)
        )
        context.insert(product)
        context.insert(change)
        try context.save()
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(nfd, nfc)
        XCTAssertNotEqual(Array(nfd.unicodeScalars), Array(nfc.unicodeScalars))
        XCTAssertEqual(Array(try XCTUnwrap(product.productName).unicodeScalars), Array(nfd.unicodeScalars))

        let first = try CatalogTextPendingRepair.repair(
            context: context, ownerUserID: owner, storeIdentity: .anonymous
        )
        XCTAssertEqual(first.repairedProducts, 1)
        XCTAssertEqual(first.repairedCount, 1)
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(change.changeID, changeID.uuidString.lowercased())
        XCTAssertEqual(change.idempotencyKey, idempotencyKey)
        XCTAssertEqual(change.status, .pending)
        XCTAssertEqual(change.intendedFingerprintHash, LocalPendingChangeLogicalKey.productFingerprintHash(product))
        let afterFirst = LocalPendingChangeCASToken(change)
        let createdAt = change.createdAt

        let persistedContext = ModelContext(context.container)
        let persistedProducts = try persistedContext.fetch(FetchDescriptor<Product>())
        XCTAssertEqual(persistedProducts.count, 1)
        let persistedProduct = try XCTUnwrap(persistedProducts.first)
        XCTAssertEqual(persistedProduct.barcode, barcode)
        XCTAssertEqual(Array(try XCTUnwrap(persistedProduct.productName).unicodeScalars), Array(nfc.unicodeScalars))
        let persistedChanges = try persistedContext.fetch(FetchDescriptor<LocalPendingChange>())
        XCTAssertEqual(persistedChanges.count, 1)
        XCTAssertEqual(LocalPendingChangeCASToken(try XCTUnwrap(persistedChanges.first)), afterFirst)

        let second = try CatalogTextPendingRepair.repair(
            context: context, ownerUserID: owner, storeIdentity: .anonymous
        )
        XCTAssertEqual(second.repairedCount, 0)
        XCTAssertFalse(context.hasChanges)
        let finalChanges = try context.fetch(FetchDescriptor<LocalPendingChange>())
        XCTAssertEqual(finalChanges.count, 1)
        let finalChange = try XCTUnwrap(finalChanges.first)
        XCTAssertEqual(LocalPendingChangeCASToken(finalChange), afterFirst)
        XCTAssertEqual(finalChange.createdAt, createdAt)
        XCTAssertEqual(Array(try XCTUnwrap(product.productName).unicodeScalars), Array(nfc.unicodeScalars))
    }

    func testPendingRepairPreflightRejectsAtomicallyBeforeAnyMutation() throws {
        let context = try makeContext()
        let owner = UUID()
        let first = Product(
            barcode: " TASK140_ATOMIC_1 ",
            productName: " Primo\nNome "
        )
        let invalid = Product(
            barcode: "TASK140_ATOMIC_2",
            productName: "Bad\u{200B}Name"
        )
        context.insert(first)
        context.insert(invalid)

        let firstChange = LocalPendingChange(
            ownerUserID: owner,
            storeId: LocalStoreIdentity.anonymous.storeId,
            localStoreId: LocalStoreIdentity.anonymous.localStoreId,
            entityKind: .product,
            operation: .update,
            origin: .manualCatalogSave,
            logicalKey: LocalPendingChangeLogicalKey.product(
                remoteID: nil,
                barcode: first.barcode
            ),
            changedFields: ["productName"],
            intendedFingerprintHash:
                LocalPendingChangeLogicalKey.productFingerprintHash(first),
            createdAt: Date(timeIntervalSinceReferenceDate: 1),
            updatedAt: Date(timeIntervalSinceReferenceDate: 1)
        )
        let invalidChange = LocalPendingChange(
            ownerUserID: owner,
            storeId: LocalStoreIdentity.anonymous.storeId,
            localStoreId: LocalStoreIdentity.anonymous.localStoreId,
            entityKind: .product,
            operation: .update,
            origin: .manualCatalogSave,
            logicalKey: LocalPendingChangeLogicalKey.product(
                remoteID: nil,
                barcode: invalid.barcode
            ),
            changedFields: ["productName"],
            intendedFingerprintHash:
                LocalPendingChangeLogicalKey.productFingerprintHash(invalid),
            createdAt: Date(timeIntervalSinceReferenceDate: 2),
            updatedAt: Date(timeIntervalSinceReferenceDate: 2)
        )
        context.insert(firstChange)
        context.insert(invalidChange)
        try context.save()

        XCTAssertThrowsError(
            try CatalogTextPendingRepair.repair(
                context: context,
                ownerUserID: owner,
                storeIdentity: .anonymous
            )
        ) { error in
            XCTAssertEqual(
                (error as? CatalogTextValidationError)?.reason,
                .prohibitedZeroWidth
            )
        }
        XCTAssertEqual(first.barcode, " TASK140_ATOMIC_1 ")
        XCTAssertEqual(first.productName, " Primo\nNome ")
        XCTAssertEqual(firstChange.changedFields, ["productname"])
    }

    func testPendingRepairFiltersOwnerStoreScopeBeforeApplyingLimit() throws {
        let context = try makeContext()
        let owner = UUID()
        let activeIdentity = LocalStoreIdentity.anonymous
        let foreignIdentity = LocalStoreIdentity(rawValue: "foreign-store")
        let activeProduct = Product(
            barcode: " TASK140_SCOPED ",
            productName: " Active\nProduct "
        )
        let foreignProducts = [
            Product(barcode: " TASK140_FOREIGN_1 "),
            Product(barcode: " TASK140_FOREIGN_2 ")
        ]
        context.insert(activeProduct)
        foreignProducts.forEach(context.insert)

        context.insert(
            LocalPendingChange(
                ownerUserID: owner,
                storeId: activeIdentity.storeId,
                localStoreId: activeIdentity.localStoreId,
                entityKind: .product,
                operation: .update,
                origin: .manualCatalogSave,
                logicalKey: LocalPendingChangeLogicalKey.product(
                    remoteID: nil,
                    barcode: activeProduct.barcode
                )
            )
        )
        for product in foreignProducts {
            context.insert(
                LocalPendingChange(
                    ownerUserID: owner,
                    storeId: foreignIdentity.storeId,
                    localStoreId: foreignIdentity.localStoreId,
                    entityKind: .product,
                    operation: .update,
                    origin: .manualCatalogSave,
                    logicalKey: LocalPendingChangeLogicalKey.product(
                        remoteID: nil,
                        barcode: product.barcode
                    )
                )
            )
        }
        try context.save()

        let result = try CatalogTextPendingRepair.repair(
            context: context,
            ownerUserID: owner,
            storeIdentity: activeIdentity,
            limit: 1
        )

        XCTAssertEqual(result.repairedProducts, 1)
        XCTAssertEqual(activeProduct.barcode, "TASK140_SCOPED")
        XCTAssertEqual(activeProduct.productName, "Active Product")
        XCTAssertEqual(foreignProducts[0].barcode, " TASK140_FOREIGN_1 ")
        XCTAssertEqual(foreignProducts[1].barcode, " TASK140_FOREIGN_2 ")
    }

    func testPendingRepairOfSingleRemoteProductRejectsDuplicateBeforeMutation() throws {
        let context = try makeContext()
        let owner = UUID()
        let identity = LocalStoreIdentity.anonymous
        let remoteID = UUID()
        let target = Product(barcode: "TARGET", productName: " Original ")
        let sibling = Product(barcode: "SIBLING", productName: " Sibling ")
        target.remoteID = remoteID
        sibling.remoteID = remoteID
        context.insert(target)
        context.insert(sibling)
        let change = LocalPendingChange(
            ownerUserID: owner,
            storeId: identity.storeId,
            localStoreId: identity.localStoreId,
            entityKind: .product,
            operation: .update,
            origin: .manualCatalogSave,
            logicalKey: LocalPendingChangeLogicalKey.product(remoteID: remoteID, barcode: target.barcode)
        )
        context.insert(change)
        try context.save()
        func repair() throws -> Int {
            try CatalogTextPendingRepair.repair(context: context, ownerUserID: owner,
                                                storeIdentity: identity).repairedCount
        }
        XCTAssertThrowsError(try repair()) {
            XCTAssertEqual($0 as? CatalogTextPendingRepairError, .ambiguousTarget)
        }
        XCTAssertEqual(target.productName, " Original ")
        XCTAssertEqual(sibling.productName, " Sibling ")
        sibling.remoteID = nil
        target.remoteID = nil
        try context.save()
        XCTAssertEqual(try repair(), 0)
        target.remoteID = remoteID
        try context.save()
        XCTAssertEqual(try repair(), 1)
        XCTAssertEqual(target.productName, "Original")
        XCTAssertEqual(sibling.productName, " Sibling ")
        XCTAssertEqual(try repair(), 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocalPendingChange>()).map(\.changeID), [change.changeID])
    }

    func testMobileCatalogPreviewRejectsStaleOrUnscopedRows() async throws {
        let owner = UUID(), shop = UUID(), product = UUID()
        let scope = CatalogPreview.Scope(owner: owner, shop: shop, device: "test",
            generation: UUID(), stamp: "one", revision: 1)
        let query = try CatalogPreview.Query(scope: scope, text: "", exact: "000041", after: nil)
        let body = Data("""
        {"contract_version":1,"principal_id":"\(owner)","shop_id":"\(shop)","next":null,
         "rows":[{"id":"\(product)","barcode":"000041","product_name":"茶具","retail_price":9.99,
                  "updated_at":"2026-01-01T00:00:00Z"}]}
        """.utf8)
        let page = try CatalogPreview.decode(body, scope: scope, query: query)
        XCTAssertEqual(page.rows.first?.id, product)
        XCTAssertEqual(page.rows.first?.retail_price, Decimal(string: "9.99"))
        for original in ["000041", owner.uuidString, shop.uuidString] {
            let other = original == "000041" ? "41" : UUID().uuidString
            let altered = String(decoding: body, as: UTF8.self).replacingOccurrences(of: original, with: other)
            XCTAssertThrowsError(try CatalogPreview.decode(Data(altered.utf8), scope: scope, query: query))
        }
        let queryTooLong = String(repeating: "茶", count: 342)
        XCTAssertThrowsError(try CatalogPreview.Query(scope: scope, text: queryTooLong, exact: nil, after: nil))
        final class State: Sendable {
            @MainActor var revision = 1
        }
        let state = State()
        do {
            _ = try await CatalogPreview.read(scope: scope, query: query, current: { state.revision == 1 }) {
                await MainActor.run { state.revision = 3 }
                return body
            }
            XCTFail("La risposta precedente è stata pubblicata")
        } catch is CancellationError {}
        do {
            _ = try await CatalogPreview.read(scope: scope, query: query, current: { true }) {
                throw AutomaticSyncFailure.http(status: 403)
            }
            XCTFail("Il rifiuto non equivale a un catalogo vuoto")
        } catch CatalogPreview.Issue.denied {}
    }

    func testNewerScanWinsBeforeThePreviousLookupCanPublish() throws {
        try checkCatalogInMemoryAndOnDisk { context in
            context.insert(Product(barcode: "000001"))
            context.insert(Product(barcode: "000041"))
            try context.save()
            let scope = CatalogLocalReader.Scope(context, owner: nil)
            let first = CatalogLocalReader.Scan(scope: scope)
            let second = CatalogLocalReader.Scan(scope: scope)
            var active = first.id
            var displayed: String?
            var checks = 0

            // At A's post-fetch check, deliver B while A's result is still pending.
            let late = CatalogLocalReader.lookup("000001", in: context, scan: first, current: {
                checks += 1
                if checks == 2 {
                    active = second.id
                    let newer = CatalogLocalReader.lookup("000041", in: context, scan: second,
                        current: { active == second.id }, canWrite: { true })
                    if case let .found(product) = newer { displayed = product.barcode }
                }
                return active == first.id
            }, canWrite: { true })
            guard case .superseded = late else { return XCTFail("La prima lettura è stata superata") }
            XCTAssertEqual(displayed, "000041")
        }
    }

    func testNumericSearchPreservesAllFieldsOrderingAndDeletionIdentity() throws {
        try checkCatalogInMemoryAndOnDisk(assertNumericSearch)
    }

    func testCatalogRelationCountsAndReassignmentAreScopedBeyondTheFirstPage() throws {
        try checkCatalogInMemoryAndOnDisk { context in
            let a = Supplier(name: "Origine")
            let b = Supplier(name: "Destinazione")
            let c = ProductCategory(name: "Categoria")
            let d = ProductCategory(name: "Altro")
            for n in 1...127 {
                let row = Product(barcode: "LINK-\(n)", productName: "Articolo",
                                  supplier: n > 100 ? a : b, category: n > 110 ? c : d)
                if n == 122 { row.remoteDeletedAt = Date(timeIntervalSince1970: 1) }
                context.insert(row)
            }
            try context.save()
            let source = CatalogRelation.supplier(a.persistentModelID)
            let category = CatalogRelation.category(c.persistentModelID)
            XCTAssertEqual(try source.count(in: context), 27)
            XCTAssertEqual(try category.count(in: context), 17)
            XCTAssertThrowsError(try category.confirmation(in: context, displayedCount: nil))
            XCTAssertThrowsError(try source.confirmation(in: context, displayedCount: 26))
            let intent = try source.confirmation(in: context, displayedCount: 27)
            let otherIntent = try category.confirmation(in: context, displayedCount: 17)
            XCTAssertThrowsError(try category.productsForReassignment(in: context, confirmation: intent))
            XCTAssertThrowsError(try source.productsForReassignment(in: context, confirmation: nil))
            let substitute = Product(barcode: "LINK-128", supplier: a)
            context.insert(substitute)
            try context.save()
            XCTAssertThrowsError(try source.productsForReassignment(in: ModelContext(context.container), confirmation: intent))
            let first = try XCTUnwrap(context.fetch(FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == "LINK-101" })).first)
            first.supplier = b
            try context.save()
            XCTAssertEqual(try source.count(in: context), 27)
            XCTAssertThrowsError(try source.productsForReassignment(in: ModelContext(context.container), confirmation: intent))
            first.supplier = a
            context.delete(substitute)
            try context.save()
            let rows = try source.productsForReassignment(in: context, confirmation: intent)
            XCTAssertEqual(Set(rows.map(\.barcode)), Set((101...127).filter { $0 != 122 }.map { "LINK-\($0)" }))
            for row in rows { row.supplier = b }
            try context.save()
            let other = ModelContext(context.container)
            XCTAssertEqual(try source.count(in: other), 1)
            XCTAssertEqual(try CatalogRelation.supplier(b.persistentModelID).count(in: other), 126)
            XCTAssertEqual(try category.productsForReassignment(in: other, confirmation: otherIntent).count, 16)
            XCTAssertThrowsError(try source.productsForReassignment(in: other, confirmation: intent))
        }
    }

    func testCatalogBarcodeOrderMatchesMobileCursorAcrossPages() throws {
        try checkCatalogInMemoryAndOnDisk(assertByteOrder)
    }

    private func checkCatalogInMemoryAndOnDisk(_ check: (ModelContext) throws -> Void) throws {
        try check(makeContext())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([Product.self, Supplier.self, ProductCategory.self, ProductPrice.self, HistoryEntry.self])
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("catalog.store"),
                                               cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        try check(context)
    }

    private func assertByteOrder(in context: ModelContext) throws {
        let codes = [
            "0", "00", "1", "10", "100", "2", "02", "%", "_", "ABC", "abc", "A1", "a0", "!",
            "é", "А", "Я", "中", "中文", "茶具", "半角", "Á", "À", "A", "a", "Z", "z", "zz",
            "Æ", "ß", "あ", "Ａ", "😀", "𠀀", "☕", "𐐀", "٣", "９", "ε", "Ω", "ö", "ø",
            "Č", "🧾", "가", "５", "e\u{301}"
        ]
        let restored = DatabaseView.CatalogSearch(text: "é", exact: Data("é".utf8))
        let scanned = restored.scanned("e\u{301}")
        XCTAssertNotEqual(restored, scanned)
        XCTAssertEqual(scanned.exact, Data("e\u{301}".utf8))
        XCTAssertEqual(Data(scanned.text.utf8), scanned.exact)
        let typed = DatabaseView.CatalogSearch(text: "é", exact: nil)
        XCTAssertNotEqual(typed, restored)
        XCTAssertNotEqual(typed, typed.scanned("e\u{301}"))
        XCTAssertNil(typed.scanned("e\u{301}").exact)
        let expected = codes.map { Data($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
        for code in codes { context.insert(Product(barcode: code, productName: "Sonda 619")) }
        try context.save()
        for search in [restored, scanned] {
            let item = try XCTUnwrap(CatalogLocalReader.exact(search.text, in: context))
            let filtered = try CatalogWindow().search(in: context, filter: .init(search.text, exact: search.exact))
            XCTAssertEqual(filtered.codes.map { Data($0.utf8) }, [item.databaseRowID])
        }
        for text in ["", "619", "Sonda"] {
            var result: [Data] = []
            for offset in stride(from: 0, to: expected.count, by: CatalogWindow.step) {
                let page = try CatalogWindow(offset: offset).search(in: context, filter: .init(text))
                let actual = try page.resolve(in: context).map(\.databaseRowID)
                XCTAssertEqual(actual, Array(expected.dropFirst(offset).prefix(20)), text)
                XCTAssertEqual(page.hasNext, offset + 20 < expected.count, text)
                result += actual
            }
            XCTAssertEqual(result, expected, text)
            if !text.isEmpty {
                var current = CatalogWindow()
                let first = try current.search(in: context, filter: .init(text))
                let cursor = try XCTUnwrap(first.continuation)
                current.forward()
                let more = try current.search(in: context, filter: .init(text), resuming: cursor)
                XCTAssertEqual(try more.resolve(in: context).map(\.databaseRowID), Array(expected.prefix(40)))
                XCTAssertEqual(more.read, 21)
                let other = try current.search(in: context, filter: .init("assente"), resuming: cursor)
                XCTAssertTrue(other.codes.isEmpty)
                current.forward()
                let last = try current.search(in: context, filter: .init(text), resuming: more.continuation)
                XCTAssertEqual(try last.resolve(in: context).map(\.databaseRowID), expected)
                XCTAssertEqual(last.read, 7)
                XCTAssertNil(last.continuation)
            }
            let restored = try CatalogWindow().search(in: context, filter: .init(text), anchor: expected[38])
            XCTAssertEqual(restored.window.offset, 28)
            XCTAssertEqual(restored.codes.dropFirst(10).first.map { Data($0.utf8) }, expected[38])
        }
        for code in codes {
            let item = try XCTUnwrap(CatalogLocalReader.exact(code, in: context))
            XCTAssertEqual(item.databaseRowID, Data(code.utf8))
        }
    }

    private func assertNumericSearch(in context: ModelContext) throws {
        let owner = UUID()
        let access = CatalogLocalReader.Scope(context, owner: owner)
        let pageScope = DatabaseView.CatalogPageScope(access: access, qualification: 3)
        XCTAssertEqual(pageScope, .init(access: access, qualification: 3))
        XCTAssertNotEqual(pageScope, .init(access: access, qualification: 4),
                          "A new body proof must restart the same filter even if its lease is unchanged")
        XCTAssertNotEqual(pageScope, .init(access: .init(context, owner: UUID()), qualification: 3))
        let supplier = Supplier(name: "Terra 876")
        let category = ProductCategory(name: "茶具 765")
        context.insert(supplier)
        context.insert(category)
        for i in (1...41).reversed() {
            context.insert(Product(barcode: String(format: "%06d", i),
                itemNumber: i == 41 ? "LOT-99" : nil,
                productName: i == 41 ? "CAFE\u{301} 70%_X" : "Prodotto",
                secondProductName: i == 41 ? "青柠" : nil,
                supplier: i == 41 ? supplier : nil, category: i == 41 ? category : nil))
        }
        try context.save()
        let page = try context.fetch(CatalogWindow().descriptor)
        XCTAssertEqual(page.count, 21, "20 visibili e una sentinella")
        let first = try CatalogWindow().search(in: context, filter: .init(""))
        XCTAssertEqual(first.codes, (1...20).map { String(format: "%06d", $0) })
        XCTAssertTrue(first.hasNext)
        XCTAssertEqual(first.total, 41)
        let second = try CatalogWindow(offset: 20).search(in: context, filter: .init(""))
        XCTAssertEqual(try second.resolve(in: context).map(\.barcode), (21...40).map { String(format: "%06d", $0) })
        XCTAssertTrue(second.hasNext)
        XCTAssertEqual(second.read, 21)
        let last = try CatalogWindow(offset: 40).search(in: context, filter: .init(""))
        XCTAssertEqual(last.codes, ["000041"])
        XCTAssertFalse(last.hasNext)
        let anchored = try CatalogWindow().search(in: context, filter: .init(""), anchor: Data("000041".utf8))
        XCTAssertTrue(anchored.codes.contains("000041"))
        for term in ["Prodotto", "000"] {
            let restored = try CatalogWindow().search(in: context, filter: .init(term), anchor: Data("000039".utf8))
            XCTAssertTrue(restored.codes.contains("000039"), term)
            XCTAssertLessThanOrEqual(restored.codes.count, 20)
        }
        for query in ["  café ", "青柠", "lot-99", "Terra", "茶具", "%", "_", "876", "765"] {
            let result = try CatalogWindow().search(in: context, filter: .init(query))
            XCTAssertEqual(result.codes, ["000041"], query)
        }
        XCTAssertEqual(try CatalogWindow().search(in: context, filter: .init("cafe")).codes, [])
        for term in ["TERRA", "茶具", "café", "%_"] {
            let result = try CatalogWindow().search(in: context, filter: .init(term))
            XCTAssertEqual(result.codes, ["000041"], term)
            XCTAssertLessThan(result.read, 41, term)
        }
        let none = try CatalogWindow().search(in: context, filter: .init("Prodotto", allowed: []))
        XCTAssertEqual(none.codes, [])
        XCTAssertEqual(none.read, 0)
        XCTAssertEqual(none.total, 0)
        let short = CatalogWindow.Filter("00004", exact: Data("00004".utf8))
        XCTAssertEqual(try CatalogWindow().search(in: context, filter: short).codes, [])
        let full = CatalogWindow.Filter("000041", exact: Data("000041".utf8))
        XCTAssertEqual(try CatalogWindow().search(in: context, filter: full).codes, ["000041"])
        var window = CatalogWindow()
        for _ in 1...8 { window.forward() }
        XCTAssertEqual(window.limit, 100)
        XCTAssertEqual(window.offset, 80)
        window.backward()
        XCTAssertEqual(window.offset, 60)
        // La sincronizzazione incrementale conserva il record di cancellazione.
        // Una cancellazione che sopraggiunge durante la lettura invalida la pagina.
        let visible = try first.resolve(in: context)
        XCTAssertTrue(CatalogWindow.allActive(visible))
        let retired = try XCTUnwrap(CatalogLocalReader.exact("000001", in: context))
        let lastRetired = try XCTUnwrap(CatalogLocalReader.exact("000041", in: context))
        retired.remoteDeletedAt = Date()
        lastRetired.remoteDeletedAt = Date()
        try context.save()
        XCTAssertThrowsError(try first.resolve(in: context))
        XCTAssertFalse(CatalogWindow.allActive(visible))
        XCTAssertThrowsError(try CatalogLocalReader.exact("000001", in: context))
        XCTAssertFalse(CatalogWindow.Filter("").includes(retired))
        XCTAssertEqual(try context.fetch(CatalogWindow().descriptor).first?.barcode, "000002")
        let remaining = try CatalogWindow().search(in: context, filter: .init(""))
        XCTAssertEqual(remaining.total, 39)
        XCTAssertEqual(remaining.codes, (2...21).map { String(format: "%06d", $0) })
        let tail = try CatalogWindow(offset: 20).search(in: context, filter: .init(""))
        XCTAssertEqual(tail.codes, (22...40).map { String(format: "%06d", $0) })
        XCTAssertFalse(tail.hasNext)
        XCTAssertEqual(try CatalogWindow().search(in: context, filter: .init(""), anchor: Data("000040".utf8))
            .window.offset, 28)
        for query in ["000001", "876", "青柠", "café", "70%_"] {
            XCTAssertEqual(try CatalogWindow().search(in: context, filter: .init(query)).codes, [], query)
        }
        XCTAssertEqual(try CatalogWindow().search(in: context, filter: .init("prod")).codes, remaining.codes)
        retired.remoteDeletedAt = nil
        lastRetired.remoteDeletedAt = nil
        try context.save()

        let composed = Product(barcode: "é")
        context.insert(composed)
        try context.save()
        XCTAssertNil(try CatalogLocalReader.exact("e\u{301}", in: context))
        XCTAssertEqual(try CatalogLocalReader.exact("é", in: context)?.persistentModelID, composed.persistentModelID)
        XCTAssertEqual(try CatalogLocalReader.exact("000041", in: context)?.barcode, "000041")
        XCTAssertNil(try CatalogLocalReader.exact("41", in: context))
        let scan = CatalogLocalReader.Scan(scope: .init(context, owner: nil))
        var checks = 0
        let invalidated = CatalogLocalReader.lookup("000041", in: context, scan: scan,
            current: { checks += 1; return checks == 1 }, canWrite: { true })
        guard case .superseded = invalidated else { return XCTFail("La lettura ritirata deve essere scartata") }
        let missing = CatalogLocalReader.lookup("41", in: context, scan: scan,
            current: { true }, canWrite: { true })
        guard case .verificationRequired = missing else { return XCTFail("La copia non è qualificata") }
        for query in ["876", "765"] {
            let descriptor = try XCTUnwrap(DatabaseView.searchCandidates(for: query))
            XCTAssertEqual(try context.fetch(descriptor).map(\.barcode), ["000041"], query)
        }
        XCTAssertNil(DatabaseView.searchCandidates(for: "Test 45"))
        XCTAssertNil(DatabaseView.searchCandidates(for: "１２３"))
        let rows = [
            Product(barcode: "A", productName: "Tè 456z"),
            Product(barcode: "D456"),
            Product(barcode: "B", itemNumber: "foo456"),
            Product(barcode: "C", secondProductName: "变456"),
            Product(barcode: "E", productName: "senza cifre")
        ]
        rows.forEach(context.insert)
        for i in 0..<1_000 {
            context.insert(Product(barcode: "Z" + String(10000 + i), productName: "campione456"))
        }
        try context.save()
        let search = try XCTUnwrap(DatabaseView.searchCandidates(for: "456"))
        XCTAssertNil(search.fetchLimit)
        let candidates = try context.fetch(search)
        let all = try context.fetch(FetchDescriptor<Product>(sortBy: [SortDescriptor(\Product.barcode)]))
        let expected = all.filter { row in
            [row.barcode, row.itemNumber, row.productName, row.secondProductName]
                .contains(where: { $0?.contains("456") == true })
        }
        XCTAssertEqual(candidates.count, 1_004)
        let broad = try CatalogWindow().search(in: context, filter: .init("456"))
        XCTAssertEqual(broad.codes, candidates.prefix(20).map(\.barcode))
        XCTAssertEqual(broad.total, 1_004)
        var nextWindow = CatalogWindow()
        var resumedPage = broad
        for _ in 1...6 {
            nextWindow.forward()
            resumedPage = try nextWindow.search(in: context, filter: .init("456"), resuming: try XCTUnwrap(resumedPage.continuation))
            let wanted = candidates.dropFirst(nextWindow.offset).prefix(nextWindow.limit)
            XCTAssertEqual(try resumedPage.resolve(in: context).map(\.databaseRowID), wanted.map(\.databaseRowID))
            XCTAssertEqual(resumedPage.read, CatalogWindow.step + 1)
        }
        XCTAssertEqual(nextWindow.offset, 40)
        XCTAssertEqual(nextWindow.limit, 100)

        // La riga non ancora mostrata è stata ritirata. Non si può
        // riutilizzare la posizione, anche se il prefiltro SQL la include.
        let boundary = candidates[20]
        boundary.remoteDeletedAt = Date()
        try context.save()
        var expanded = CatalogWindow()
        expanded.forward()
        let direct = try expanded.search(in: context, filter: .init("456"))
        let fallback = try expanded.search(in: context, filter: .init("456"), resuming: broad.continuation)
        XCTAssertEqual(fallback.codes, direct.codes)
        XCTAssertFalse(fallback.codes.contains(boundary.barcode))
        XCTAssertEqual(fallback.read, direct.read + CatalogWindow.step + 1)
        boundary.remoteDeletedAt = nil
        try context.save()
        XCTAssertEqual(try CatalogWindow().search(in: context, filter: .init("Z10999")).codes, ["Z10999"])
        XCTAssertEqual(candidates.map(\.databaseRowID), expected.map(\.databaseRowID))
        let anchor = candidates[999].databaseRowID
        let offsets = IndexSet(integer: 999)
        XCTAssertTrue(DatabaseView.deletionTargets(at: offsets, displayed: candidates, current: all).isEmpty)
        let selected = DatabaseView.deletionTargets(at: offsets, displayed: candidates, current: expected)
        XCTAssertEqual(selected.map(\.databaseRowID), [anchor])
        let target = try XCTUnwrap(selected.first)
        target.productName = "articolo 456 modificato"
        try context.save()
        XCTAssertEqual(try context.fetch(search)[999].databaseRowID, anchor)
        context.delete(target)
        try context.save()
        let updated = try context.fetch(search)
        XCTAssertFalse(updated.contains { $0.databaseRowID == anchor })
        XCTAssertEqual(updated.count, 1_003)
        XCTAssertTrue(DatabaseView.deletionTargets(at: offsets, displayed: candidates, current: updated).isEmpty)
    }

    func testEditedBarcodeConflictRetainsTrimmedAndScalarIdentityOnDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema([Product.self, Supplier.self, ProductCategory.self, ProductPrice.self, HistoryEntry.self])
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("catalog.store"),
                                               cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        let target = Product(barcode: "A-456")
        context.insert(target)
        let values = ["AAA-456", "a-456", "e\u{301}", "ABC%_456", " 456 ", "XXA-456XX"]
        for value in values { context.insert(Product(barcode: value)) }
        try context.save()
        func conflict(_ barcode: String) throws -> Bool {
            try EditProductView.hasBarcodeConflict(barcode, excluding: target, in: context)
        }
        XCTAssertFalse(try conflict("A-456"))
        XCTAssertTrue(try conflict("456"))
        XCTAssertTrue(try conflict("ABC%_456"))
        XCTAssertFalse(try conflict("é"))
        XCTAssertTrue(try conflict("e\u{301}"))
        context.insert(Product(barcode: "\u{00a0}A-456  "))
        try context.save()
        XCTAssertTrue(try conflict("A-456"))
    }

    func testPendingRepairIndexesTargetsAcrossReasonableCatalogScale() throws {
        let context = try makeContext()
        let owner = UUID()
        for index in 0..<1_500 {
            context.insert(
                Product(
                    barcode: String(format: "TASK140_SCALE_%04d", index),
                    productName: "Unrelated \(index)"
                )
            )
        }

        var targets: [Product] = []
        for index in 0..<20 {
            let product = Product(
                barcode: String(format: " TASK140_TARGET_%02d ", index),
                productName: " Target\n\(index) "
            )
            targets.append(product)
            context.insert(product)
            context.insert(
                LocalPendingChange(
                    ownerUserID: owner,
                    storeId: LocalStoreIdentity.anonymous.storeId,
                    localStoreId: LocalStoreIdentity.anonymous.localStoreId,
                    entityKind: .product,
                    operation: .update,
                    origin: .manualCatalogSave,
                    logicalKey: LocalPendingChangeLogicalKey.product(
                        remoteID: nil,
                        barcode: product.barcode
                    ),
                    changedFields: ["productName"]
                )
            )
        }
        try context.save()

        let result = try CatalogTextPendingRepair.repair(
            context: context,
            ownerUserID: owner,
            storeIdentity: .anonymous,
            limit: targets.count
        )

        XCTAssertEqual(result.repairedProducts, targets.count)
        XCTAssertTrue(targets.allSatisfy {
            !$0.barcode.hasPrefix(" ") && !$0.barcode.hasSuffix(" ")
        })
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<LocalPendingChange>()).count,
            targets.count
        )
    }

    func testFullCatalogExportPreflightRejectsUnreferencedNamedEntities() throws {
        let product = Product(barcode: "TASK140_EXPORT_VALID")
        let invalidSupplier = Supplier(name: "Bad\u{200B}Supplier")
        let validCategory = ProductCategory(name: "Valid Category")

        XCTAssertThrowsError(
            try CatalogTextPersistenceBoundary.validateFullCatalogExport(
                products: [product],
                suppliers: [invalidSupplier],
                categories: [validCategory]
            )
        ) { error in
            XCTAssertEqual(
                error as? CatalogTextValidationError,
                CatalogTextValidationError(
                    field: .supplierName,
                    reason: .prohibitedZeroWidth
                )
            )
        }

        invalidSupplier.name = "Valid Supplier"
        let invalidCategory = ProductCategory(name: "Bad\u{200B}Category")
        XCTAssertThrowsError(
            try CatalogTextPersistenceBoundary.validateFullCatalogExport(
                products: [product],
                suppliers: [invalidSupplier],
                categories: [invalidCategory]
            )
        ) { error in
            XCTAssertEqual(
                error as? CatalogTextValidationError,
                CatalogTextValidationError(
                    field: .categoryName,
                    reason: .prohibitedZeroWidth
                )
            )
        }
    }

    func testInboundCatalogApplyCanonicalizesWithoutCreatingLocalPendingChange() throws {
        let context = try makeContext()
        let owner = UUID()
        let supplierResult = try applyTargetedSupplier(
            RemoteInventorySupplierRow(
                id: UUID(),
                ownerUserID: owner,
                name: " Fornitore\nInbound ",
                updatedAt: "2026-07-27T00:00:00Z",
                deletedAt: nil
            ),
            context: context
        )
        let supplier = try XCTUnwrap(supplierResult.supplier)
        XCTAssertEqual(supplier.name, "Fornitore Inbound")

        let productResult = try applyTargetedProduct(
            RemoteInventoryProductRow(
                id: UUID(),
                ownerUserID: owner,
                barcode: "TASK140_INBOUND",
                itemNumber: " ITEM-IN ",
                productName: " Prodotto\nInbound ",
                secondProductName: "Secondo\tNome",
                purchasePrice: 4,
                retailPrice: 8,
                supplierID: supplier.remoteID,
                categoryID: nil,
                stockQuantity: 2,
                updatedAt: "2026-07-27T00:00:00Z",
                deletedAt: nil
            ),
            supplier: supplier,
            category: nil,
            context: context
        )

        XCTAssertTrue(productResult.inserted)
        let product = try XCTUnwrap(
            context.fetch(FetchDescriptor<Product>()).first
        )
        XCTAssertEqual(product.itemNumber, "ITEM-IN")
        XCTAssertEqual(product.productName, "Prodotto Inbound")
        XCTAssertEqual(product.secondProductName, "Secondo Nome")
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<LocalPendingChange>()).isEmpty
        )
    }

    func testInboundRejectsStrictIdentityWithControl() throws {
        let context = try makeContext()
        let row = RemoteInventoryProductRow(
            id: UUID(),
            ownerUserID: UUID(),
            barcode: "TASK140\nBAD",
            itemNumber: nil,
            productName: "Prodotto",
            secondProductName: nil,
            purchasePrice: nil,
            retailPrice: nil,
            supplierID: nil,
            categoryID: nil,
            stockQuantity: nil,
            updatedAt: "2026-07-27T00:00:00Z",
            deletedAt: nil
        )

        XCTAssertThrowsError(
            try applyTargetedProduct(
                row,
                supplier: nil,
                category: nil,
                context: context
            )
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<Product>()).isEmpty)
        XCTAssertTrue(
            try context.fetch(FetchDescriptor<LocalPendingChange>()).isEmpty
        )
    }

    func testAllSupportedLocalizationsContainCatalogTextMessages() throws {
        let keys = [
            "catalog.text.error.prohibited_control",
            "catalog.text.error.prohibited_zero_width",
            "catalog.text.error.too_long",
            "catalog.text.import.normalized_warning",
            "catalog.text.import.apply_blocked",
            "catalog.text.csv.unclosed_quote"
        ]
        for language in ["en", "it", "es", "zh-Hans"] {
            let path = try XCTUnwrap(
                Bundle.main.path(forResource: language, ofType: "lproj"),
                language
            )
            let bundle = try XCTUnwrap(Bundle(path: path), language)
            for key in keys {
                XCTAssertNotEqual(
                    bundle.localizedString(forKey: key, value: key, table: nil),
                    key,
                    "\(language): \(key)"
                )
            }
        }
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([
            Product.self,
            Supplier.self,
            ProductCategory.self,
            HistoryEntry.self,
            ProductPrice.self,
            SupabaseCatalogBaselineRun.self,
            SupabaseCatalogBaselineRecord.self,
            SyncEventOutboxEntry.self,
            LocalPendingChange.self
        ])
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true
        )
        let container = try ModelContainer(
            for: schema,
            configurations: [configuration]
        )
        Self.retainedContainers.append(container)
        return ModelContext(container)
    }
}
