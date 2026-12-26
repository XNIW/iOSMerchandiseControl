import SwiftUI
import SwiftData
import UIKit
import Combine
import UniformTypeIdentifiers
import xlsxwriter

extension Product {
    // Catalog identities preserve the exact scalars. Swift String equality
    // would merge distinct composed and decomposed barcodes in the list.
    var databaseRowID: Data { Data(barcode.utf8) }
}

nonisolated private struct DatabaseImportProgressSnapshot: Sendable {
    let stage: DatabaseImportProgressStage
    let processedCount: Int
    let totalCount: Int
}

nonisolated private struct ImportApplyPayload: Sendable {
    let newProducts: [ProductDraft]
    let updatedProducts: [ProductUpdateDraft]
    let pendingPriceHistoryEntries: [PendingPriceHistoryImportEntry]
    let alreadyPresentPriceHistoryCount: Int
    let unresolvedPriceHistoryCount: Int
    let pendingSupplierNames: [String]
    let pendingCategoryNames: [String]
    let recordPriceHistory: Bool
    let ownerUserID: UUID?
    let verifiedScope: Task126VerifiedOwnerStoreScope?

    var productsTotalCount: Int {
        newProducts.count + updatedProducts.count
    }
}

nonisolated private struct ImportExistingProductSnapshot: Sendable {
    let barcode: String
    let itemNumber: String?
    let productName: String?
    let secondProductName: String?
    let purchasePrice: Double?
    let retailPrice: Double?
    let stockQuantity: Double?
    let supplierName: String?
    let categoryName: String?

    init(_ product: Product) {
        barcode = product.barcode
        itemNumber = product.itemNumber
        productName = product.productName
        secondProductName = product.secondProductName
        purchasePrice = product.purchasePrice
        retailPrice = product.retailPrice
        stockQuantity = product.stockQuantity
        supplierName = product.supplier?.name
        categoryName = product.category?.name
    }

    var draft: ProductDraft {
        ProductDraft(
            barcode: barcode,
            itemNumber: itemNumber,
            productName: productName,
            secondProductName: secondProductName,
            purchasePrice: purchasePrice,
            retailPrice: retailPrice,
            stockQuantity: stockQuantity,
            supplierName: supplierName,
            categoryName: categoryName
        )
    }
}

nonisolated private struct ImportApplyProductsResult: Sendable {
    let productsInserted: Int
    let productsUpdated: Int
    let suppliersCreated: Int
    let categoriesCreated: Int
}

nonisolated private struct ImportApplyResult: Sendable {
    let productsInserted: Int
    let productsUpdated: Int
    let suppliersCreated: Int
    let categoriesCreated: Int
    let priceHistoryInserted: Int
    let priceHistoryAlreadyPresent: Int
    let priceHistoryUnresolved: Int
    let priceHistoryError: String?

    var priceHistoryProcessedCount: Int {
        priceHistoryInserted + priceHistoryAlreadyPresent + priceHistoryUnresolved
    }
}

nonisolated private enum FullImportResultKind: Sendable {
    case success
    case error
    case cancelled
}

nonisolated private struct FullImportResultMetric: Identifiable, Sendable {
    let id = UUID()
    let label: String
    let value: String
}

nonisolated private struct FullImportResultPayload: Identifiable, Sendable {
    let id = UUID()
    let kind: FullImportResultKind
    let title: String
    let summary: String
    let metrics: [FullImportResultMetric]
    let notes: [String]
}

nonisolated private struct ImportApplyPriceHistoryResult: Sendable {
    let insertedCount: Int
    let alreadyPresentCount: Int
    let unresolvedCount: Int

    var totalCount: Int {
        insertedCount + alreadyPresentCount + unresolvedCount
    }
}

nonisolated private struct PriceHistoryApplyFailure: LocalizedError, Sendable {
    let insertedCount: Int
    let alreadyPresentCount: Int
    let unresolvedCount: Int
    let message: String

    var errorDescription: String? {
        message
    }
}

nonisolated private enum DatabaseImportProgressStage: Sendable {
    case parsingExcel
    case parsingSheet(String)
    case analyzing
    case applyingProducts
    case applyingPriceHistory
}

nonisolated private enum DatabaseImportJobKind: Sendable {
    case analysisImport
    case fullDatabaseImport
}

nonisolated private enum DatabaseImportOperationPhase: Sendable {
    case idle
    case preparing
    case awaitingConfirmation
    case applying
}

nonisolated private struct PendingPriceHistoryImportEntry: Sendable {
    let barcode: String
    let type: PriceType
    let price: Double
    let effectiveAt: Date
    let source: String
}

nonisolated private struct PendingFullImportContext: Sendable {
    let priceHistoryEntries: [PendingPriceHistoryImportEntry]
    let alreadyPresentPriceHistoryCount: Int
    let unresolvedPriceHistoryCount: Int
    let pendingSupplierNames: [String]
    let pendingCategoryNames: [String]
    let suppressAutomaticProductPriceHistory: Bool

    var hasWorkToApply: Bool {
        !priceHistoryEntries.isEmpty || !pendingSupplierNames.isEmpty || !pendingCategoryNames.isEmpty
    }
}

nonisolated private enum DatabaseImportPreparationError: Error, Sendable {
    case invalidWorkbook
    case missingProductsSheet
    case barcodeColumnMissing
}

nonisolated private struct DatabaseImportRowErrorPayload: Sendable {
    let rowNumber: Int
    let reasonKeys: [String]
    let rowContent: [String: String]
    let blocksApply: Bool
}

nonisolated private struct DatabaseImportAnalysisPayload: Sendable {
    let newProducts: [ProductDraft]
    let updatedProducts: [ProductUpdateDraft]
    let errors: [DatabaseImportRowErrorPayload]
    let warnings: [ProductDuplicateWarning]
    let normalizationWarnings: [ProductImportNormalizationWarning]
    let totalInputRows: Int
}

nonisolated private struct PreparedImportAnalysis: Sendable {
    let analysis: DatabaseImportAnalysisPayload
    let pendingFullImportContext: PendingFullImportContext?
    let nonProductSummary: NonProductDeltaSummary?
}

nonisolated private struct NamedEntitySheetAnalysis: Sendable {
    let names: [String]
    let errors: [DatabaseImportRowErrorPayload]
    let normalizationWarnings: [ProductImportNormalizationWarning]
}

nonisolated private struct PriceHistoryFingerprint: Hashable, Sendable {
    let barcode: String
    let type: PriceType
    let effectiveAtEpochSeconds: Int64
    let priceFixed4: Int64
    let source: String
}

@MainActor
private enum DatabaseImportUILocalizer {
    static func progressText(for snapshot: DatabaseImportProgressSnapshot) -> String {
        let prefix: String
        switch snapshot.stage {
        case .parsingExcel:
            prefix = L("database.progress.parsing_excel")
        case .parsingSheet(let sheetName):
            prefix = L("database.progress.parsing_sheet", sheetName)
        case .analyzing:
            prefix = L("database.progress.analyzing")
        case .applyingProducts:
            prefix = L("database.progress.applying_products")
        case .applyingPriceHistory:
            prefix = L("database.progress.applying_price_history")
        }

        guard snapshot.totalCount > 0 else {
            return prefix
        }

        return "\(prefix) \(snapshot.processedCount) / \(snapshot.totalCount)"
    }

    static func analysisResult(from payload: DatabaseImportAnalysisPayload) -> ProductImportAnalysisResult {
        ProductImportAnalysisResult(
            newProducts: payload.newProducts,
            updatedProducts: payload.updatedProducts,
            errors: payload.errors.map { error in
                ProductImportRowError(
                    rowNumber: error.rowNumber,
                    reasonKeys: error.reasonKeys,
                    rowContent: error.rowContent,
                    blocksApply: error.blocksApply
                )
            },
            warnings: payload.warnings,
            normalizationWarnings: payload.normalizationWarnings,
            totalInputRows: payload.totalInputRows
        )
    }

    static func importErrorMessage(for error: Error) -> String {
        if let importError = error as? DatabaseImportPreparationError {
            switch importError {
            case .invalidWorkbook:
                return L("database.progress.invalid_workbook")
            case .missingProductsSheet:
                return L("database.progress.missing_products_sheet")
            case .barcodeColumnMissing:
                return L("database.error.barcode_column_missing")
            }
        }

        if let localizedError = error as? LocalizedError {
            return localizedError.errorDescription ?? localizedError.localizedDescription
        }

        return L("database.error.import_excel", error.localizedDescription)
    }

    static func fullImportSuccessResult(from result: ImportApplyResult) -> FullImportResultPayload {
        var metrics: [FullImportResultMetric] = [
            FullImportResultMetric(
                label: L("database.full_import.result.products_inserted"),
                value: String(result.productsInserted)
            ),
            FullImportResultMetric(
                label: L("database.full_import.result.products_updated"),
                value: String(result.productsUpdated)
            )
        ]

        if result.priceHistoryInserted > 0 {
            metrics.append(
                FullImportResultMetric(
                    label: L("database.full_import.result.price_history_saved"),
                    value: String(result.priceHistoryInserted)
                )
            )
        }

        if result.suppliersCreated > 0 {
            metrics.append(
                FullImportResultMetric(
                    label: L("database.full_import.result.suppliers_created"),
                    value: String(result.suppliersCreated)
                )
            )
        }

        if result.categoriesCreated > 0 {
            metrics.append(
                FullImportResultMetric(
                    label: L("database.full_import.result.categories_created"),
                    value: String(result.categoriesCreated)
                )
            )
        }

        if result.priceHistoryUnresolved > 0 {
            metrics.append(
                FullImportResultMetric(
                    label: L("database.full_import.result.price_history_unresolved"),
                    value: String(result.priceHistoryUnresolved)
                )
            )
        }

        var notes: [String] = []
        if let priceHistoryError = result.priceHistoryError {
            notes.append(L("database.full_import.result.price_history_error_note", priceHistoryError))
        }

        return FullImportResultPayload(
            kind: .success,
            title: L("database.progress.completed_title"),
            summary: result.priceHistoryError == nil
                ? L("database.full_import.result.success_summary")
                : L("database.full_import.result.partial_summary"),
            metrics: metrics,
            notes: notes
        )
    }

    static func fullImportErrorResult(message: String) -> FullImportResultPayload {
        FullImportResultPayload(
            kind: .error,
            title: L("database.error.import_title"),
            summary: L("database.full_import.result.error_summary"),
            metrics: [],
            notes: [message]
        )
    }

    static func fullImportCancelledResult() -> FullImportResultPayload {
        FullImportResultPayload(
            kind: .cancelled,
            title: L("database.full_import.result.cancelled_title"),
            summary: L("database.full_import.result.cancelled_summary"),
            metrics: [],
            notes: []
        )
    }

}

nonisolated private enum DatabaseImportPipeline {
    private static let importSaveBatchSize = 250
    private static let importProgressBatchSize = 25
    private static let fullDatabaseTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let priceHistoryHeaderAliases: [String: [String]] = [
        "productBarcode": ["productbarcode", "barcode", "product_barcode"],
        "timestamp": ["timestamp", "date", "data"],
        "type": ["type", "tipo", "pricetype"],
        "oldPrice": ["oldprice", "old_price", "prevprice", "priceold"],
        "newPrice": ["newprice", "new_price", "price"],
        "source": ["source", "sorgente"]
    ]
    private static let fullDatabasePriceHistorySource = "IMPORT_DB_FULL"

    static func prepareProductsImport(
        from url: URL,
        modelContainer: ModelContainer,
        onProgress: @escaping @Sendable (DatabaseImportProgressSnapshot) async -> Void
    ) async throws -> PreparedImportAnalysis {
        try await Task.detached(priority: .userInitiated) {
            await onProgress(DatabaseImportProgressSnapshot(stage: .parsingExcel, processedCount: 0, totalCount: 0))
            let parsingStartedAt = Date()
            let (_, normalizedHeader, dataRows) = try ExcelAnalyzer.readAndAnalyzeExcel(from: url)
            logTiming(
                phase: "parsing",
                sheet: nil,
                elapsed: Date().timeIntervalSince(parsingStartedAt),
                rows: dataRows.count
            )

            await onProgress(DatabaseImportProgressSnapshot(stage: .analyzing, processedCount: 0, totalCount: 0))
            let analyzeStartedAt = Date()
            let backgroundContext = ModelContext(modelContainer)
            let existingProducts = try fetchExistingProductSnapshots(in: backgroundContext)
            let analysis = try analyzeImport(
                header: normalizedHeader,
                dataRows: dataRows,
                existingProducts: existingProducts
            )
            logTiming(
                phase: "analyze",
                sheet: "Products",
                elapsed: Date().timeIntervalSince(analyzeStartedAt),
                rows: dataRows.count
            )

            return PreparedImportAnalysis(
                analysis: analysis,
                pendingFullImportContext: nil,
                nonProductSummary: nil
            )
        }.value
    }

    static func prepareFullDatabaseImport(
        from url: URL,
        modelContainer: ModelContainer,
        onProgress: @escaping @Sendable (DatabaseImportProgressSnapshot) async -> Void
    ) async throws -> PreparedImportAnalysis {
        try Task.checkCancellation()

        let workbook: ExcelAnalyzer.XLSXWorkbookSession
        let sheetNames: [String]
        do {
            workbook = try ExcelAnalyzer.openXLSXWorkbook(at: url)
            sheetNames = try ExcelAnalyzer.listSheetNames(in: workbook)
        } catch let resourceError as ExcelImportResourceError {
            throw resourceError
        } catch {
            throw DatabaseImportPreparationError.invalidWorkbook
        }

        try Task.checkCancellation()

        let sheetNameMap = Dictionary(
            uniqueKeysWithValues: sheetNames.map { (normalizedSheetName($0), $0) }
        )
        let backgroundContext = ModelContext(modelContainer)
        let supplierSheetAnalysis: NamedEntitySheetAnalysis
        let categorySheetAnalysis: NamedEntitySheetAnalysis

        if let suppliersSheetName = sheetNameMap[normalizedSheetName("Suppliers")] {
            await onProgress(DatabaseImportProgressSnapshot(stage: .parsingSheet(suppliersSheetName), processedCount: 0, totalCount: 0))
            try Task.checkCancellation()
            let parsingStartedAt = Date()
            supplierSheetAnalysis = try readNamedEntitiesSheet(
                in: workbook,
                sheetName: suppliersSheetName,
                fieldKey: AndroidImportKey.supplier,
                field: .supplierName
            )
            logTiming(
                phase: "parsing",
                sheet: suppliersSheetName,
                elapsed: Date().timeIntervalSince(parsingStartedAt),
                rows: supplierSheetAnalysis.names.count
            )
            try Task.checkCancellation()
        } else {
            supplierSheetAnalysis = NamedEntitySheetAnalysis(
                names: [],
                errors: [],
                normalizationWarnings: []
            )
        }

        if let categoriesSheetName = sheetNameMap[normalizedSheetName("Categories")] {
            await onProgress(DatabaseImportProgressSnapshot(stage: .parsingSheet(categoriesSheetName), processedCount: 0, totalCount: 0))
            try Task.checkCancellation()
            let parsingStartedAt = Date()
            categorySheetAnalysis = try readNamedEntitiesSheet(
                in: workbook,
                sheetName: categoriesSheetName,
                fieldKey: AndroidImportKey.category,
                field: .categoryName
            )
            logTiming(
                phase: "parsing",
                sheet: categoriesSheetName,
                elapsed: Date().timeIntervalSince(parsingStartedAt),
                rows: categorySheetAnalysis.names.count
            )
            try Task.checkCancellation()
        } else {
            categorySheetAnalysis = NamedEntitySheetAnalysis(
                names: [],
                errors: [],
                normalizationWarnings: []
            )
        }

        guard let productsSheetName = sheetNameMap[normalizedSheetName("Products")] else {
            throw DatabaseImportPreparationError.missingProductsSheet
        }

        await onProgress(DatabaseImportProgressSnapshot(stage: .parsingSheet(productsSheetName), processedCount: 0, totalCount: 0))
        try Task.checkCancellation()
        let productsParsingStartedAt = Date()
        let productsRows: [[String]]
        do {
            productsRows = try ExcelAnalyzer.readSheetByName(in: workbook, sheetName: productsSheetName)
        } catch let resourceError as ExcelImportResourceError {
            throw resourceError
        } catch {
            throw DatabaseImportPreparationError.invalidWorkbook
        }

        try Task.checkCancellation()

        let (_, normalizedHeader, dataRows) = ExcelAnalyzer.analyzeSheetRows(productsRows)
        logTiming(
            phase: "parsing",
            sheet: productsSheetName,
            elapsed: Date().timeIntervalSince(productsParsingStartedAt),
            rows: dataRows.count
        )

        await onProgress(DatabaseImportProgressSnapshot(stage: .analyzing, processedCount: 0, totalCount: 0))
        try Task.checkCancellation()
        let analyzeStartedAt = Date()
        let existingProducts = try fetchExistingProductSnapshots(in: backgroundContext)
        let productAnalysis = try analyzeImport(
            header: normalizedHeader,
            dataRows: dataRows,
            existingProducts: existingProducts
        )
        let analysis = DatabaseImportAnalysisPayload(
            newProducts: productAnalysis.newProducts,
            updatedProducts: productAnalysis.updatedProducts,
            errors: productAnalysis.errors
                + supplierSheetAnalysis.errors
                + categorySheetAnalysis.errors,
            warnings: productAnalysis.warnings,
            normalizationWarnings: productAnalysis.normalizationWarnings
                + supplierSheetAnalysis.normalizationWarnings
                + categorySheetAnalysis.normalizationWarnings,
            totalInputRows: productAnalysis.totalInputRows
        )
        logTiming(
            phase: "analyze",
            sheet: productsSheetName,
            elapsed: Date().timeIntervalSince(analyzeStartedAt),
            rows: dataRows.count
        )

        try Task.checkCancellation()

        let parsedPriceHistoryEntries: [PendingPriceHistoryImportEntry]
        if let priceHistorySheetName = sheetNameMap[normalizedSheetName("PriceHistory")] {
            await onProgress(DatabaseImportProgressSnapshot(stage: .parsingSheet(priceHistorySheetName), processedCount: 0, totalCount: 0))
            try Task.checkCancellation()
            let parsingStartedAt = Date()
            parsedPriceHistoryEntries = try parsePendingPriceHistoryEntries(
                in: workbook,
                sheetNameMap: sheetNameMap
            ) ?? []
            logTiming(
                phase: "parsing",
                sheet: priceHistorySheetName,
                elapsed: Date().timeIntervalSince(parsingStartedAt),
                rows: parsedPriceHistoryEntries.count
            )
            try Task.checkCancellation()
        } else {
            parsedPriceHistoryEntries = []
        }

        let classifiedPriceHistory = try classifyParsedPriceHistoryForFullImport(
            parsedPriceHistoryEntries,
            existingProducts: existingProducts,
            newProducts: analysis.newProducts,
            updatedProducts: analysis.updatedProducts,
            in: backgroundContext
        )
        try Task.checkCancellation()
        let namedEntities = try buildPendingSuppliersCategoriesAndNonProductSummary(
            supplierSheetNames: supplierSheetAnalysis.names,
            categorySheetNames: categorySheetAnalysis.names,
            analysis: analysis,
            priceHistoryToInsertCount: classifiedPriceHistory.toInsert.count,
            priceHistoryAlreadyPresentCount: classifiedPriceHistory.alreadyPresentCount,
            priceHistoryUnresolvedCount: classifiedPriceHistory.unresolvedCount,
            in: backgroundContext
        )
        try Task.checkCancellation()
        let hasPriceHistorySheet = sheetNameMap[normalizedSheetName("PriceHistory")] != nil
        let pendingContext: PendingFullImportContext?
        if hasPriceHistorySheet || !namedEntities.pendingSupplierNames.isEmpty || !namedEntities.pendingCategoryNames.isEmpty {
            pendingContext = PendingFullImportContext(
                priceHistoryEntries: classifiedPriceHistory.toInsert,
                alreadyPresentPriceHistoryCount: classifiedPriceHistory.alreadyPresentCount,
                unresolvedPriceHistoryCount: classifiedPriceHistory.unresolvedCount,
                pendingSupplierNames: namedEntities.pendingSupplierNames,
                pendingCategoryNames: namedEntities.pendingCategoryNames,
                suppressAutomaticProductPriceHistory: hasPriceHistorySheet
            )
        } else {
            pendingContext = nil
        }

        return PreparedImportAnalysis(
            analysis: analysis,
            pendingFullImportContext: pendingContext,
            nonProductSummary: namedEntities.summary
        )
    }

    static func applyImportAnalysisInBackground(
        _ payload: ImportApplyPayload,
        modelContainer: ModelContainer,
        onProgress: @escaping @Sendable (DatabaseImportProgressSnapshot) async -> Void
    ) async throws -> ImportApplyResult {
        try await Task.detached(priority: .userInitiated) {
            let context = ModelContext(modelContainer)
            context.autosaveEnabled = false
            let productsStartedAt = Date()
            let productsResult = try await applyImportAnalysis(
                payload,
                in: context,
                onProgress: onProgress
            )
            logTiming(
                phase: "apply_products",
                sheet: nil,
                elapsed: Date().timeIntervalSince(productsStartedAt),
                rows: productsResult.productsInserted + productsResult.productsUpdated,
                extraFields: [
                    "productsInserted=\(productsResult.productsInserted)",
                    "productsUpdated=\(productsResult.productsUpdated)",
                    "suppliersCreated=\(productsResult.suppliersCreated)",
                    "categoriesCreated=\(productsResult.categoriesCreated)"
                ]
            )

            let priceHistoryStartedAt = Date()
            var priceHistoryResult = ImportApplyPriceHistoryResult(
                insertedCount: 0,
                alreadyPresentCount: payload.alreadyPresentPriceHistoryCount,
                unresolvedCount: payload.unresolvedPriceHistoryCount
            )
            var priceHistoryError: String?

            do {
                priceHistoryResult = try await applyPendingPriceHistoryImport(
                    payload.pendingPriceHistoryEntries,
                    alreadyPresentCount: payload.alreadyPresentPriceHistoryCount,
                    unresolvedCount: payload.unresolvedPriceHistoryCount,
                    ownerUserID: payload.ownerUserID,
                    verifiedScope: payload.verifiedScope,
                    in: context,
                    onProgress: onProgress
                )
                logTiming(
                    phase: "apply_price_history",
                    sheet: nil,
                    elapsed: Date().timeIntervalSince(priceHistoryStartedAt),
                    rows: priceHistoryResult.totalCount,
                    extraFields: [
                        "inserted=\(priceHistoryResult.insertedCount)",
                        "alreadyPresent=\(priceHistoryResult.alreadyPresentCount)",
                        "unresolved=\(priceHistoryResult.unresolvedCount)"
                    ]
                )
            } catch let error as PriceHistoryApplyFailure {
                priceHistoryResult = ImportApplyPriceHistoryResult(
                    insertedCount: error.insertedCount,
                    alreadyPresentCount: error.alreadyPresentCount,
                    unresolvedCount: error.unresolvedCount
                )
                priceHistoryError = error.message
                logTiming(
                    phase: "apply_price_history",
                    sheet: nil,
                    elapsed: Date().timeIntervalSince(priceHistoryStartedAt),
                    rows: priceHistoryResult.totalCount,
                    extraFields: [
                        "inserted=\(priceHistoryResult.insertedCount)",
                        "alreadyPresent=\(priceHistoryResult.alreadyPresentCount)",
                        "unresolved=\(priceHistoryResult.unresolvedCount)",
                        "error=\(error.message)"
                    ]
                )
            } catch {
                priceHistoryError = error.localizedDescription
                logTiming(
                    phase: "apply_price_history",
                    sheet: nil,
                    elapsed: Date().timeIntervalSince(priceHistoryStartedAt),
                    rows: priceHistoryResult.totalCount,
                    extraFields: ["error=\(error.localizedDescription)"]
                )
            }

            let result = ImportApplyResult(
                productsInserted: productsResult.productsInserted,
                productsUpdated: productsResult.productsUpdated,
                suppliersCreated: productsResult.suppliersCreated,
                categoriesCreated: productsResult.categoriesCreated,
                priceHistoryInserted: priceHistoryResult.insertedCount,
                priceHistoryAlreadyPresent: priceHistoryResult.alreadyPresentCount,
                priceHistoryUnresolved: priceHistoryResult.unresolvedCount,
                priceHistoryError: priceHistoryError
            )
            logApplyResult(result)
            return result
        }.value
    }

    static func cellValue(in row: [String], at index: Int) -> String {
        guard index >= 0, index < row.count else { return "" }
        return row[index]
    }

    static func parseDouble(from text: String) -> Double? {
        ProductImportCore.parseDouble(from: text)
    }

    private static func analyzeImport(
        header: [String],
        dataRows: [[String]],
        existingProducts: [ImportExistingProductSnapshot]
    ) throws -> DatabaseImportAnalysisPayload {
        guard header.contains("barcode") else {
            throw DatabaseImportPreparationError.barcodeColumnMissing
        }

        let existingProductsByBarcode: [String: ProductDraft] = Dictionary(
            uniqueKeysWithValues: existingProducts.map { ($0.barcode, $0.draft) }
        )
        let analysis = ProductImportCore.analyzeImport(
            header: header,
            dataRows: dataRows,
            existingProductsByBarcode: existingProductsByBarcode
        )

        return DatabaseImportAnalysisPayload(
            newProducts: analysis.newProducts,
            updatedProducts: analysis.updatedProducts,
            errors: analysis.errors.map { error in
                DatabaseImportRowErrorPayload(
                    rowNumber: error.rowNumber,
                    reasonKeys: error.reasonKeys,
                    rowContent: error.rowContent,
                    blocksApply: error.blocksApply
                )
            },
            warnings: analysis.warnings,
            normalizationWarnings: analysis.normalizationWarnings,
            totalInputRows: analysis.totalInputRows
        )
    }

    private static func fetchExistingProductSnapshots(
        in context: ModelContext
    ) throws -> [ImportExistingProductSnapshot] {
        try context.fetch(FetchDescriptor<Product>()).map(ImportExistingProductSnapshot.init)
    }

    private static func readNamedEntitiesSheet(
        in workbook: ExcelAnalyzer.XLSXWorkbookSession,
        sheetName: String,
        fieldKey: String,
        field: CatalogTextField
    ) throws -> NamedEntitySheetAnalysis {
        let rows: [[String]]
        do {
            rows = try ExcelAnalyzer.readSheetByName(in: workbook, sheetName: sheetName)
        } catch let resourceError as ExcelImportResourceError {
            throw resourceError
        } catch {
            debugLogFullImport("impossibile leggere un foglio richiesto, skip.")
            return NamedEntitySheetAnalysis(
                names: [],
                errors: [],
                normalizationWarnings: []
            )
        }

        guard !rows.isEmpty else {
            debugLogFullImport("foglio richiesto vuoto, skip.")
            return NamedEntitySheetAnalysis(
                names: [],
                errors: [],
                normalizationWarnings: []
            )
        }

        let header = rows[0].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard let nameIndex = header.firstIndex(of: "name") else {
            debugLogFullImport("foglio richiesto senza colonna name, skip.")
            return NamedEntitySheetAnalysis(
                names: [],
                errors: [],
                normalizationWarnings: []
            )
        }

        guard rows.count > 1 else {
            debugLogFullImport("foglio richiesto con soli header, skip.")
            return NamedEntitySheetAnalysis(
                names: [],
                errors: [],
                normalizationWarnings: []
            )
        }

        var names: [String] = []
        var errors: [DatabaseImportRowErrorPayload] = []
        var normalizationWarnings: [ProductImportNormalizationWarning] = []

        for (offset, row) in rows.dropFirst().enumerated() {
            let rawName = cellValue(in: row, at: nameIndex)
            let outcome = CatalogTextPolicy.display(
                rawName,
                required: false,
                maximumUTF16Length: field.maximumUTF16Length
            )
            switch outcome {
            case let .unchanged(value):
                if !value.isEmpty {
                    names.append(value)
                }
            case let .normalized(value, changes):
                if !value.isEmpty {
                    names.append(value)
                }
                normalizationWarnings.append(
                    ProductImportNormalizationWarning(
                        rowNumber: offset + 2,
                        fields: [
                            ProductImportFieldNormalization(
                                fieldKey: fieldKey,
                                changes: changes
                            )
                        ]
                    )
                )
            case let .rejected(reason):
                errors.append(
                    DatabaseImportRowErrorPayload(
                        rowNumber: offset + 2,
                        reasonKeys: [reason.localizationKey],
                        rowContent: [fieldKey: "[catalog-text:\(reason.rawValue)]"],
                        blocksApply: true
                    )
                )
            }
        }

        return NamedEntitySheetAnalysis(
            names: normalizedUniqueSortedNames(names),
            errors: errors,
            normalizationWarnings: normalizationWarnings
        )
    }

    private static func normalizeNamedEntityName(_ rawName: String?) -> String? {
        normalizedImportNamedEntityName(rawName)
    }

    private static func normalizedUniqueSortedNames<S: Sequence>(_ names: S) -> [String] where S.Element == String {
        var namesByKey: [String: String] = [:]
        for rawName in names {
            guard let displayName = normalizeNamedEntityName(rawName),
                  let key = ProductImportCore.normalizedRelationKey(displayName),
                  namesByKey[key] == nil else {
                continue
            }
            namesByKey[key] = displayName
        }
        return namesByKey.values.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    private static func normalizedFullDatabasePriceHistorySource(_ rawSource: String?) -> String {
        normalizeNamedEntityName(rawSource) ?? fullDatabasePriceHistorySource
    }

    private static func makePriceHistoryFingerprint(
        barcode: String,
        type: PriceType,
        effectiveAt: Date,
        price: Double,
        source: String?
    ) -> PriceHistoryFingerprint {
        PriceHistoryFingerprint(
            barcode: barcode,
            type: type,
            effectiveAtEpochSeconds: Int64(floor(effectiveAt.timeIntervalSince1970)),
            priceFixed4: Int64((price * 10_000).rounded()),
            source: normalizedFullDatabasePriceHistorySource(source)
        )
    }

    private static func referencedSupplierKeys(
        from analysis: DatabaseImportAnalysisPayload
    ) -> Set<String> {
        var keys = Set(analysis.newProducts.compactMap { ProductImportCore.normalizedRelationKey($0.supplierName) })
        for update in analysis.updatedProducts where update.changedFields.contains(.supplierName) {
            if let key = ProductImportCore.normalizedRelationKey(update.new.supplierName) {
                keys.insert(key)
            }
        }
        return keys
    }

    private static func referencedCategoryKeys(
        from analysis: DatabaseImportAnalysisPayload
    ) -> Set<String> {
        var keys = Set(analysis.newProducts.compactMap { ProductImportCore.normalizedRelationKey($0.categoryName) })
        for update in analysis.updatedProducts where update.changedFields.contains(.categoryName) {
            if let key = ProductImportCore.normalizedRelationKey(update.new.categoryName) {
                keys.insert(key)
            }
        }
        return keys
    }

    private static func buildPendingSuppliersCategoriesAndNonProductSummary(
        supplierSheetNames: [String],
        categorySheetNames: [String],
        analysis: DatabaseImportAnalysisPayload,
        priceHistoryToInsertCount: Int,
        priceHistoryAlreadyPresentCount: Int,
        priceHistoryUnresolvedCount: Int,
        in context: ModelContext
    ) throws -> (
        pendingSupplierNames: [String],
        pendingCategoryNames: [String],
        summary: NonProductDeltaSummary
    ) {
        let existingSupplierKeys = Set(
            try context.fetch(FetchDescriptor<Supplier>()).compactMap { ProductImportCore.normalizedRelationKey($0.name) }
        )
        let existingCategoryKeys = Set(
            try context.fetch(FetchDescriptor<ProductCategory>()).compactMap { ProductImportCore.normalizedRelationKey($0.name) }
        )

        let pendingSupplierNames = normalizedUniqueSortedNames(supplierSheetNames)
            .filter { name in
                ProductImportCore.normalizedRelationKey(name).map { !existingSupplierKeys.contains($0) } ?? false
            }
        let pendingCategoryNames = normalizedUniqueSortedNames(categorySheetNames)
            .filter { name in
                ProductImportCore.normalizedRelationKey(name).map { !existingCategoryKeys.contains($0) } ?? false
            }

        let suppliersToAdd = Set(pendingSupplierNames.compactMap(ProductImportCore.normalizedRelationKey))
            .union(referencedSupplierKeys(from: analysis).filter { !existingSupplierKeys.contains($0) })
        let categoriesToAdd = Set(pendingCategoryNames.compactMap(ProductImportCore.normalizedRelationKey))
            .union(referencedCategoryKeys(from: analysis).filter { !existingCategoryKeys.contains($0) })

        return (
            pendingSupplierNames: pendingSupplierNames,
            pendingCategoryNames: pendingCategoryNames,
            summary: NonProductDeltaSummary(
                suppliersToAdd: suppliersToAdd.count,
                categoriesToAdd: categoriesToAdd.count,
                priceHistoryToInsert: priceHistoryToInsertCount,
                priceHistoryAlreadyPresent: priceHistoryAlreadyPresentCount,
                priceHistoryUnresolved: priceHistoryUnresolvedCount
            )
        )
    }

    private static func logTiming(
        phase: String,
        sheet: String?,
        elapsed: TimeInterval,
        rows: Int,
        extraFields: [String] = []
    ) {
        #if DEBUG
        let formattedElapsed = String(format: "%.2f", elapsed)
        var fields = ["phase=\(phase)", "elapsed=\(formattedElapsed)s", "rows=\(rows)"]
        if let sheet {
            fields.insert("sheet=\(sheet)", at: 1)
        }
        fields.append(contentsOf: extraFields)
        print("[TASK-011] \(fields.joined(separator: " "))")
        #endif
    }

    private static func debugLogFullImport(_ message: @autoclosure () -> String) {
        #if DEBUG
        debugPrint("Full import: \(message())")
        #endif
    }

    private static func logApplyResult(_ result: ImportApplyResult) {
        #if DEBUG
        var fields = [
            "phase=apply_result",
            "productsInserted=\(result.productsInserted)",
            "productsUpdated=\(result.productsUpdated)",
            "suppliersCreated=\(result.suppliersCreated)",
            "categoriesCreated=\(result.categoriesCreated)",
            "priceHistoryInserted=\(result.priceHistoryInserted)",
            "priceHistoryAlreadyPresent=\(result.priceHistoryAlreadyPresent)",
            "priceHistoryUnresolved=\(result.priceHistoryUnresolved)"
        ]
        fields.append("priceHistoryError=\(result.priceHistoryError ?? "nil")")
        print("[TASK-011] \(fields.joined(separator: " "))")
        #endif
    }

    private static func applyImportAnalysis(
        _ payload: ImportApplyPayload,
        in context: ModelContext,
        onProgress: @escaping @Sendable (DatabaseImportProgressSnapshot) async -> Void
    ) async throws -> ImportApplyProductsResult {
        let totalCount = payload.productsTotalCount
        await reportImportProgress(
            stage: .applyingProducts,
            processedCount: 0,
            totalCount: totalCount,
            onProgress: onProgress,
            force: true
        )
        try Task.checkCancellation()
        let modelContainer = context.container
        var insertedCount = 0
        var updatedCount = 0
        var createdSupplierKeys = Set<String>()
        var createdCategoryKeys = Set<String>()
        var processedCount = 0

        if !payload.pendingSupplierNames.isEmpty || !payload.pendingCategoryNames.isEmpty {
            let createdNames = try withImportMutationFence(
                verifiedScope: payload.verifiedScope,
                modelContainer: modelContainer,
                ownerUserID: payload.ownerUserID
            ) { batchContext in
                do {
                    let resolver = try ProductImportNamedEntityResolver(
                        context: batchContext,
                        existingSuppliers: try batchContext.fetch(FetchDescriptor<Supplier>()),
                        existingCategories: try batchContext.fetch(FetchDescriptor<ProductCategory>())
                    )
                    let accumulator = LocalPendingChangeAccumulator(
                        context: batchContext,
                        ownerUserID: payload.ownerUserID
                    )
                    try resolver.preloadSuppliers(named: payload.pendingSupplierNames)
                    try resolver.preloadCategories(named: payload.pendingCategoryNames)
                    try resolver.createdSuppliers.forEach {
                        try accumulator.recordSupplierChange(
                            supplier: $0,
                            operation: .create,
                            origin: .confirmedImport
                        )
                    }
                    try resolver.createdCategories.forEach {
                        try accumulator.recordCategoryChange(
                            category: $0,
                            operation: .create,
                            origin: .confirmedImport
                        )
                    }
                    try batchContext.save()
                    return (
                        resolver.createdSuppliers.compactMap {
                            ProductImportCore.normalizedRelationKey($0.name)
                        },
                        resolver.createdCategories.compactMap {
                            ProductImportCore.normalizedRelationKey($0.name)
                        }
                    )
                } catch {
                    batchContext.rollback()
                    throw error
                }
            }
            createdSupplierKeys.formUnion(createdNames.0)
            createdCategoryKeys.formUnion(createdNames.1)
        }

        for start in stride(from: 0, to: payload.newProducts.count, by: importSaveBatchSize) {
            try Task.checkCancellation()
            let end = min(start + importSaveBatchSize, payload.newProducts.count)
            let batch = Array(payload.newProducts[start..<end])
            let barcodes = batch.map(\.barcode)
            let batchResult = try withImportMutationFence(
                verifiedScope: payload.verifiedScope,
                modelContainer: modelContainer,
                ownerUserID: payload.ownerUserID
            ) { batchContext in
                do {
                    let existingProducts = try batchContext.fetch(FetchDescriptor<Product>(
                        predicate: #Predicate<Product> { barcodes.contains($0.barcode) }
                    ))
                    var productsByBarcode = Dictionary(
                        existingProducts.map { ($0.barcode, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let resolver = try ProductImportNamedEntityResolver(
                        context: batchContext,
                        existingSuppliers: try batchContext.fetch(FetchDescriptor<Supplier>()),
                        existingCategories: try batchContext.fetch(FetchDescriptor<ProductCategory>())
                    )
                    let accumulator = LocalPendingChangeAccumulator(
                        context: batchContext,
                        ownerUserID: payload.ownerUserID
                    )
                    for draft in batch {
                        guard productsByBarcode[draft.barcode] == nil else {
                            throw NSError(
                                domain: "ImportExcelApply",
                                code: 7,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "The local catalog changed after import analysis."
                                ]
                            )
                        }
                        let inserted = try autoreleasepool { () -> (Product, [ProductPrice]) in
                            var priceChanges: [ProductPrice] = []
                            let product = try ProductImportCore.insertProduct(
                                from: draft,
                                in: batchContext,
                                resolver: resolver,
                                recordPriceHistory: payload.recordPriceHistory,
                                onPriceHistoryCreated: { priceChanges.append($0) }
                            )
                            productsByBarcode[draft.barcode] = product
                            return (product, priceChanges)
                        }
                        try accumulator.recordProductChange(
                            product: inserted.0,
                            operation: .create,
                            origin: .confirmedImport,
                            changedFields: DatabaseView.createChangedFields
                        )
                        try inserted.1.forEach {
                            try accumulator.recordProductPriceChange(
                                price: $0,
                                origin: .confirmedImport
                            )
                        }
                    }
                    try resolver.createdSuppliers.forEach {
                        try accumulator.recordSupplierChange(
                            supplier: $0,
                            operation: .create,
                            origin: .confirmedImport
                        )
                    }
                    try resolver.createdCategories.forEach {
                        try accumulator.recordCategoryChange(
                            category: $0,
                            operation: .create,
                            origin: .confirmedImport
                        )
                    }
                    try batchContext.save()
                    return (
                        batch.count,
                        resolver.createdSuppliers.compactMap {
                            ProductImportCore.normalizedRelationKey($0.name)
                        },
                        resolver.createdCategories.compactMap {
                            ProductImportCore.normalizedRelationKey($0.name)
                        }
                    )
                } catch {
                    batchContext.rollback()
                    throw error
                }
            }
            insertedCount += batchResult.0
            processedCount += batchResult.0
            createdSupplierKeys.formUnion(batchResult.1)
            createdCategoryKeys.formUnion(batchResult.2)
            await reportImportProgress(
                stage: .applyingProducts,
                processedCount: processedCount,
                totalCount: totalCount,
                onProgress: onProgress
            )
        }

        for start in stride(from: 0, to: payload.updatedProducts.count, by: importSaveBatchSize) {
            try Task.checkCancellation()
            let end = min(start + importSaveBatchSize, payload.updatedProducts.count)
            let batch = Array(payload.updatedProducts[start..<end])
            let barcodes = batch.map(\.barcode)
            let batchResult = try withImportMutationFence(
                verifiedScope: payload.verifiedScope,
                modelContainer: modelContainer,
                ownerUserID: payload.ownerUserID
            ) { batchContext in
                do {
                    let existingProducts = try batchContext.fetch(FetchDescriptor<Product>(
                        predicate: #Predicate<Product> { barcodes.contains($0.barcode) }
                    ))
                    let productsByBarcode = Dictionary(
                        existingProducts.map { ($0.barcode, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let resolver = try ProductImportNamedEntityResolver(
                        context: batchContext,
                        existingSuppliers: try batchContext.fetch(FetchDescriptor<Supplier>()),
                        existingCategories: try batchContext.fetch(FetchDescriptor<ProductCategory>())
                    )
                    let accumulator = LocalPendingChangeAccumulator(
                        context: batchContext,
                        ownerUserID: payload.ownerUserID
                    )
                    for update in batch {
                        guard let product = productsByBarcode[update.barcode] else {
                            throw NSError(
                                domain: "ImportExcelApply",
                                code: 8,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "The product changed after import analysis."
                                ]
                            )
                        }
                        let currentDraft = ImportExistingProductSnapshot(product).draft
                        guard product.remoteDeletedAt == nil,
                              update.old.barcode == currentDraft.barcode,
                              ProductUpdateDraft.computeChangedFields(
                                old: update.old,
                                new: currentDraft
                              ).isEmpty else {
                            throw NSError(
                                domain: "ImportExcelApply",
                                code: 9,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "The product changed after import analysis."
                                ]
                            )
                        }
                        let baselineHash = LocalPendingChangeLogicalKey
                            .productFingerprintHash(product)
                        let priceChanges = try autoreleasepool {
                            try ProductImportCore.applyUpdate(
                                update,
                                to: product,
                                in: batchContext,
                                resolver: resolver,
                                recordPriceHistory: payload.recordPriceHistory
                            )
                        }
                        try accumulator.recordProductChange(
                            product: product,
                            operation: .update,
                            origin: .confirmedImport,
                            changedFields: update.changedFields.map(\.rawValue),
                            baselineFingerprintHash: baselineHash
                        )
                        try priceChanges.forEach {
                            try accumulator.recordProductPriceChange(
                                price: $0,
                                origin: .confirmedImport
                            )
                        }
                    }
                    try resolver.createdSuppliers.forEach {
                        try accumulator.recordSupplierChange(
                            supplier: $0,
                            operation: .create,
                            origin: .confirmedImport
                        )
                    }
                    try resolver.createdCategories.forEach {
                        try accumulator.recordCategoryChange(
                            category: $0,
                            operation: .create,
                            origin: .confirmedImport
                        )
                    }
                    try batchContext.save()
                    return (
                        batch.count,
                        resolver.createdSuppliers.compactMap {
                            ProductImportCore.normalizedRelationKey($0.name)
                        },
                        resolver.createdCategories.compactMap {
                            ProductImportCore.normalizedRelationKey($0.name)
                        }
                    )
                } catch {
                    batchContext.rollback()
                    throw error
                }
            }
            updatedCount += batchResult.0
            processedCount += batchResult.0
            createdSupplierKeys.formUnion(batchResult.1)
            createdCategoryKeys.formUnion(batchResult.2)
            await reportImportProgress(
                stage: .applyingProducts,
                processedCount: processedCount,
                totalCount: totalCount,
                onProgress: onProgress
            )
        }

        let result = ImportApplyProductsResult(
            productsInserted: insertedCount,
            productsUpdated: updatedCount,
            suppliersCreated: createdSupplierKeys.count,
            categoriesCreated: createdCategoryKeys.count
        )

        await reportImportProgress(
            stage: .applyingProducts,
            processedCount: result.productsInserted + result.productsUpdated,
            totalCount: totalCount,
            onProgress: onProgress,
            force: true
        )
        await Task.yield()
        return result
    }

    private static func parsePendingPriceHistoryEntries(
        in workbook: ExcelAnalyzer.XLSXWorkbookSession,
        sheetNameMap: [String: String]
    ) throws -> [PendingPriceHistoryImportEntry]? {
        guard let sheetName = sheetNameMap[normalizedSheetName("PriceHistory")] else {
            return nil
        }

        let entries: [PendingPriceHistoryImportEntry]
        do {
            let rows = try ExcelAnalyzer.readSheetByName(in: workbook, sheetName: sheetName)
            guard !rows.isEmpty else {
                debugLogFullImport("foglio storico prezzi vuoto, skip.")
                return nil
            }

            let header = rows[0].map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            guard let barcodeIndex = indexForPriceHistoryColumn("productBarcode", in: header),
                  let timestampIndex = indexForPriceHistoryColumn("timestamp", in: header),
                  let typeIndex = indexForPriceHistoryColumn("type", in: header),
                  let newPriceIndex = indexForPriceHistoryColumn("newPrice", in: header) else {
                debugLogFullImport("foglio storico prezzi con header non valido, skip.")
                return nil
            }

            let sourceIndex = indexForPriceHistoryColumn("source", in: header)
            var parsedEntries: [PendingPriceHistoryImportEntry] = []

            if rows.count > 1 {
                for row in rows.dropFirst() {
                    let barcode = cellValue(in: row, at: barcodeIndex)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !barcode.isEmpty else { continue }

                    let typeRaw = cellValue(in: row, at: typeIndex)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    guard let type = parsePriceType(typeRaw) else { continue }

                    let priceRaw = cellValue(in: row, at: newPriceIndex)
                    guard let price = parseDouble(from: priceRaw) else { continue }

                    let timestampRaw = cellValue(in: row, at: timestampIndex)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let effectiveAt = parseFullDatabaseTimestamp(timestampRaw) ?? Date()

                    parsedEntries.append(
                        PendingPriceHistoryImportEntry(
                            barcode: barcode,
                            type: type,
                            price: price,
                            effectiveAt: effectiveAt,
                            source: normalizedFullDatabasePriceHistorySource(
                                sourceIndex.map { cellValue(in: row, at: $0) }
                            )
                        )
                    )
                }
            }
            entries = parsedEntries
        } catch let resourceError as ExcelImportResourceError {
            throw resourceError
        } catch {
            debugLogFullImport("impossibile leggere il foglio storico prezzi, skip.")
            return nil
        }

        return entries
    }

    private static func classifyParsedPriceHistoryForFullImport(
        _ entries: [PendingPriceHistoryImportEntry],
        existingProducts: [ImportExistingProductSnapshot],
        newProducts: [ProductDraft],
        updatedProducts: [ProductUpdateDraft],
        in context: ModelContext
    ) throws -> (
        toInsert: [PendingPriceHistoryImportEntry],
        alreadyPresentCount: Int,
        unresolvedCount: Int
    ) {
        guard !entries.isEmpty else {
            return (toInsert: [], alreadyPresentCount: 0, unresolvedCount: 0)
        }

        let existingPriceHistory = try context.fetch(FetchDescriptor<ProductPrice>())
        var knownFingerprints = Set(
            existingPriceHistory.compactMap { entry -> PriceHistoryFingerprint? in
                guard let barcode = entry.product?.barcode.trimmingCharacters(in: .whitespacesAndNewlines),
                      !barcode.isEmpty else {
                    return nil
                }

                return makePriceHistoryFingerprint(
                    barcode: barcode,
                    type: entry.type,
                    effectiveAt: entry.effectiveAt,
                    price: entry.price,
                    source: entry.source
                )
            }
        )
        var resolvableBarcodes = Set(existingProducts.map(\.barcode))
        resolvableBarcodes.formUnion(newProducts.map(\.barcode))
        resolvableBarcodes.formUnion(updatedProducts.map(\.barcode))

        var toInsert: [PendingPriceHistoryImportEntry] = []
        var alreadyPresentCount = 0
        var unresolvedCount = 0

        for entry in entries {
            guard resolvableBarcodes.contains(entry.barcode) else {
                unresolvedCount += 1
                continue
            }

            let fingerprint = makePriceHistoryFingerprint(
                barcode: entry.barcode,
                type: entry.type,
                effectiveAt: entry.effectiveAt,
                price: entry.price,
                source: entry.source
            )
            if knownFingerprints.contains(fingerprint) {
                alreadyPresentCount += 1
                continue
            }

            knownFingerprints.insert(fingerprint)
            toInsert.append(entry)
        }

        return (
            toInsert: toInsert,
            alreadyPresentCount: alreadyPresentCount,
            unresolvedCount: unresolvedCount
        )
    }

    private static func applyPendingPriceHistoryImport(
        _ entries: [PendingPriceHistoryImportEntry],
        alreadyPresentCount: Int,
        unresolvedCount: Int,
        ownerUserID: UUID?,
        verifiedScope: Task126VerifiedOwnerStoreScope?,
        in context: ModelContext,
        onProgress: @escaping @Sendable (DatabaseImportProgressSnapshot) async -> Void
    ) async throws -> ImportApplyPriceHistoryResult {
        guard !entries.isEmpty else {
            return ImportApplyPriceHistoryResult(
                insertedCount: 0,
                alreadyPresentCount: alreadyPresentCount,
                unresolvedCount: unresolvedCount
            )
        }

        var persistedCount = 0
        var finalAlreadyPresentCount = alreadyPresentCount
        var finalUnresolvedCount = unresolvedCount

        do {
            let totalCount = entries.count
            await reportImportProgress(
                stage: .applyingPriceHistory,
                processedCount: persistedCount,
                totalCount: totalCount,
                onProgress: onProgress,
                force: true
            )
            let modelContainer = context.container
            var processedCount = 0
            for start in stride(from: 0, to: entries.count, by: importSaveBatchSize) {
                try Task.checkCancellation()
                let end = min(start + importSaveBatchSize, entries.count)
                let batch = Array(entries[start..<end])
                let barcodes = Array(Set(batch.map(\.barcode)))
                let transactionResult = try withImportMutationFence(
                    verifiedScope: verifiedScope,
                    modelContainer: modelContainer,
                    ownerUserID: ownerUserID
                ) { batchContext in
                    do {
                        let existingProducts = try batchContext.fetch(FetchDescriptor<Product>(
                            predicate: #Predicate<Product> { barcodes.contains($0.barcode) }
                        ))
                        let productsByBarcode = Dictionary(
                            existingProducts.map { ($0.barcode, $0) },
                            uniquingKeysWith: { first, _ in first }
                        )
                        var knownFingerprints = Set(
                            existingProducts.flatMap(\.priceHistory).compactMap {
                                history -> PriceHistoryFingerprint? in
                                guard let barcode = history.product?.barcode
                                    .trimmingCharacters(in: .whitespacesAndNewlines),
                                      !barcode.isEmpty else {
                                    return nil
                                }
                                return makePriceHistoryFingerprint(
                                    barcode: barcode,
                                    type: history.type,
                                    effectiveAt: history.effectiveAt,
                                    price: history.price,
                                    source: history.source
                                )
                            }
                        )
                        let now = Date()
                        let accumulator = LocalPendingChangeAccumulator(
                            context: batchContext,
                            ownerUserID: ownerUserID
                        )
                        var insertedInBatch = 0
                        var duplicatesInBatch = 0
                        var unresolvedInBatch = 0

                        for entry in batch {
                            guard let product = productsByBarcode[entry.barcode],
                                  product.remoteDeletedAt == nil else {
                                unresolvedInBatch += 1
                                continue
                            }
                            let fingerprint = makePriceHistoryFingerprint(
                                barcode: entry.barcode,
                                type: entry.type,
                                effectiveAt: entry.effectiveAt,
                                price: entry.price,
                                source: entry.source
                            )
                            guard knownFingerprints.insert(fingerprint).inserted else {
                                duplicatesInBatch += 1
                                continue
                            }
                            let history = autoreleasepool { () -> ProductPrice in
                                let history = ProductPrice(
                                    type: entry.type,
                                    price: entry.price,
                                    effectiveAt: entry.effectiveAt,
                                    source: normalizedFullDatabasePriceHistorySource(entry.source),
                                    note: nil,
                                    createdAt: now,
                                    product: product
                                )
                                batchContext.insert(history)
                                return history
                            }
                            try accumulator.recordProductPriceChange(
                                price: history,
                                origin: .confirmedImport
                            )
                            insertedInBatch += 1
                        }
                        try batchContext.save()
                        return (insertedInBatch, duplicatesInBatch, unresolvedInBatch)
                    } catch {
                        batchContext.rollback()
                        throw error
                    }
                }
                persistedCount += transactionResult.0
                finalAlreadyPresentCount += transactionResult.1
                finalUnresolvedCount += transactionResult.2
                processedCount += batch.count
                await reportImportProgress(
                    stage: .applyingPriceHistory,
                    processedCount: processedCount,
                    totalCount: totalCount,
                    onProgress: onProgress
                )
            }
            await reportImportProgress(
                stage: .applyingPriceHistory,
                processedCount: entries.count,
                totalCount: totalCount,
                onProgress: onProgress,
                force: true
            )
            await Task.yield()
            return ImportApplyPriceHistoryResult(
                insertedCount: persistedCount,
                alreadyPresentCount: finalAlreadyPresentCount,
                unresolvedCount: finalUnresolvedCount
            )
        } catch {
            throw PriceHistoryApplyFailure(
                insertedCount: persistedCount,
                alreadyPresentCount: finalAlreadyPresentCount,
                unresolvedCount: finalUnresolvedCount,
                message: error.localizedDescription
            )
        }
    }

    private static func withImportMutationFence<Result>(
        verifiedScope: Task126VerifiedOwnerStoreScope?,
        modelContainer: ModelContainer,
        ownerUserID: UUID?,
        operation: (ModelContext) throws -> Result
    ) throws -> Result {
        if let verifiedScope {
            return try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
                verifiedScope,
                operation: {
                    try Task126OwnerStoreGate
                        .validateLocalMutationContainerWithLeaseHeld(modelContainer)
                    try Task126OwnerStoreGate.markDurableProofDirtyWithLeaseHeld(modelContainer)
                    let context = ModelContext(modelContainer)
                    context.autosaveEnabled = false
                    return try operation(context)
                }
            )
        }
        return try Task126OwnerStoreGate.withLocalMutationFence(
            modelContainer: modelContainer,
            ownerUserID: ownerUserID,
            operation
        )
    }

    private static func reportImportProgress(
        stage: DatabaseImportProgressStage,
        processedCount: Int,
        totalCount: Int,
        onProgress: @escaping @Sendable (DatabaseImportProgressSnapshot) async -> Void,
        force: Bool = false
    ) async {
        guard totalCount > 0 else { return }
        guard force ||
                processedCount == totalCount ||
                processedCount.isMultiple(of: importProgressBatchSize) else {
            return
        }

        await onProgress(
            DatabaseImportProgressSnapshot(
                stage: stage,
                processedCount: processedCount,
                totalCount: totalCount
            )
        )
    }

    private static func createPriceHistoryForImport(
        product: Product,
        oldPurchase: Double?,
        newPurchase: Double?,
        oldRetail: Double?,
        newRetail: Double?,
        in context: ModelContext
    ) {
        ProductImportCore.createPriceHistoryForImport(
            product: product,
            oldPurchase: oldPurchase,
            newPurchase: newPurchase,
            oldRetail: oldRetail,
            newRetail: newRetail,
            in: context
        )
    }

    private static func normalizedSheetName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func indexForPriceHistoryColumn(
        _ logicalName: String,
        in header: [String]
    ) -> Int? {
        guard let aliases = priceHistoryHeaderAliases[logicalName] else {
            return nil
        }

        return header.firstIndex { aliases.contains($0) }
    }

    private static func parsePriceType(_ value: String) -> PriceType? {
        PriceType(rawValue: value)
    }

    private static func parseFullDatabaseTimestamp(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        return fullDatabaseTimestampFormatter.date(from: value)
    }
}

@MainActor
private final class DatabaseImportProgressState: ObservableObject, @unchecked Sendable {
    @Published var isRunning = false
    @Published var showsOverlay = false
    @Published var stageText = ""
    @Published var processedCount = 0
    @Published var totalCount = 0
    @Published var resultMessage: String?
    @Published var resultIsError = false
    @Published private(set) var jobKind: DatabaseImportJobKind?
    @Published private(set) var phase: DatabaseImportOperationPhase = .idle
    @Published private(set) var isCancellationPending = false

    var progressFraction: Double? {
        guard totalCount > 0 else { return nil }
        return Double(processedCount) / Double(totalCount)
    }

    var isFullDatabaseFlow: Bool {
        jobKind == .fullDatabaseImport
    }

    var canCancelPreparation: Bool {
        jobKind == .fullDatabaseImport
        && phase == .preparing
        && showsOverlay
        && !isCancellationPending
    }

    var resultTitle: String {
        resultIsError ? L("database.error.import_title") : L("database.progress.completed_title")
    }

    func startPreparation(
        jobKind: DatabaseImportJobKind,
        stageText: String? = nil
    ) {
        isRunning = true
        showsOverlay = true
        self.jobKind = jobKind
        phase = .preparing
        isCancellationPending = false
        self.stageText = stageText ?? L("database.progress.preparing")
        processedCount = 0
        totalCount = 0
        resultMessage = nil
        resultIsError = false
    }

    func startApplying(jobKind: DatabaseImportJobKind) {
        startPreparation(jobKind: jobKind)
        phase = .applying
    }

    func apply(_ snapshot: DatabaseImportProgressSnapshot) {
        isRunning = true
        showsOverlay = true
        isCancellationPending = false
        stageText = DatabaseImportUILocalizer.progressText(for: snapshot)
        processedCount = snapshot.processedCount
        totalCount = snapshot.totalCount
    }

    func awaitingConfirmation() {
        isRunning = true
        showsOverlay = false
        phase = .awaitingConfirmation
        isCancellationPending = false
        stageText = ""
        processedCount = 0
        totalCount = 0
    }

    func beginCancellation() {
        showsOverlay = true
        isCancellationPending = true
        stageText = L("database.progress.cancelling")
        processedCount = 0
        totalCount = 0
    }

    func resetRunningState() {
        isRunning = false
        showsOverlay = false
        jobKind = nil
        phase = .idle
        isCancellationPending = false
        stageText = ""
        processedCount = 0
        totalCount = 0
    }

    func finishSuccess(message: String) {
        resetRunningState()
        resultMessage = message
        resultIsError = false
    }

    func finishError(message: String) {
        resetRunningState()
        resultMessage = message
        resultIsError = true
    }

    func clearResult() {
        resultMessage = nil
    }
}

/// Larghezza card coerente per overlay full import (margini laterali, max su iPad).
private func importSurfaceCardWidth(for geometry: GeometryProxy) -> CGFloat {
    let raw = geometry.size.width - 64
    return min(max(raw, 280), 440)
}

struct DatabaseView: View {
    // Root admission for a proven physically empty first bootstrap is
    // presentation-only; it cannot imply a trustworthy empty catalog.
    let isFirstSnapshotPreparing: Bool
    let hasRetainedEditor: Bool
    @Environment(\.modelContext) private var context
    @Environment(\.localRootPresentationState) private var localPresentation
    @Environment(\.localModelGenerationIsCurrent) private var modelGenerationIsCurrent
    @Environment(\.localBusinessReadIsAllowed) private var localReadIsAllowed
    @Environment(\.localBusinessWriteIsAllowed) private var localWriteIsAllowed
    // ContentView already observes both stores. Its access gate revision
    // tracks the manifest, qualification and shop context, and the navigation
    // root is keyed by presentationID. Retain the live sources for callbacks
    // without invalidating the entire catalog again for the same publication.
    let generationController: SyncStoreGenerationController
    let shopContextStore: ShopContextStore
    @EnvironmentObject private var supabaseAuthViewModel: SupabaseAuthViewModel
    @EnvironmentObject private var storefrontAuthoringStore: StorefrontAuthoringStore
    @AppStorage("appLanguage") private var appLanguage: String = "system"

    @Query(CatalogWindow().descriptor) private var firstCatalogRows: [Product]
    @State private var catalogWindow = CatalogWindow()
    @State private var catalogRevision: UInt64 = 0
    @State private var catalogPage: DisplayedPage?
    @State private var catalogReadError: PageRequest?

    // A read proof may be withdrawn and published again for the same store,
    // owner and lease. Resume a pending filter only on the new qualification.
    struct CatalogPageScope: Equatable {
        let access: CatalogLocalReader.Scope
        let qualification: Int
    }

    private struct PageRequest: Equatable {
        let scope: CatalogPageScope
        let filter: CatalogWindow.Filter
        let revision: UInt64
        let window: CatalogWindow
        let presentation: String?
    }

    private struct DisplayedPage {
        let request: PageRequest
        let rows: [Product]
        let next: Bool
        let total: Int?
        var continuation: CatalogWindow.Continuation?

        var hasOnlyActiveRows: Bool { CatalogWindow.allActive(rows) }
    }

    @State private var savedProductReceipt: LocalProductSaveReceipt?
    @State private var savedProductReadback: LocalProductSaveReadback?
    @State private var selectedDatabaseSection: DatabaseSection = .products
    struct CatalogSearch: Equatable {
        let text: String
        let exact: Data?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.text.utf8.elementsEqual(rhs.text.utf8) && lhs.exact == rhs.exact
        }

        func scanned(_ code: String) -> Self {
            Self(text: code, exact: exact.map { _ in Data(code.utf8) })
        }
    }

    @State private var catalogSearch = CatalogSearch(text: "", exact: nil)
    private var barcodeFilter: String { catalogSearch.text }
    @State private var namedEntityFilter: String = ""
    @State private var storefrontFilter: StorefrontListFilter = .all
    @State private var showAddSheet = false
    @State private var namedEntityEditor: DatabaseNamedEntityEditorPresentation?
    @State private var productToEdit: Product?
    @State private var persistedConflictChangeID: String?
    @State private var conflictNavigationMessage: String?
    @State private var unresolvedProductDraft: LocalRootPresentationState.EditorDraft?
    @State private var showsUnresolvedProductDraft = false
    @State private var productForHistory: Product?
    @State private var mountedPresentationID: String?
    @State private var editorRestorationAttemptedPresentationID: String?
    @State private var productScrollAnchor: Data?
    @State private var shiftingAnchor: Data?
    @State private var restoringStorefrontFilter: StorefrontListFilter?
    @State private var restoredAnchor: Data?
    
    @State private var cameraScan: CatalogLocalReader.Scan?
    private var showScanner: Bool { cameraScan != nil }
    @State private var catalogScan: CatalogLocalReader.Scan?
    @State private var scanNotice: CatalogLocalReader.Notice?
    @State private var onlineScan: CatalogLocalReader.Notice?
    @State private var scannerFallbackFocusTask: Task<Void, Never>?
    @State private var pendingBarcodeForNewProduct: String? = nil
    @State private var productsPendingDeletion: [Product] = []
    @State private var showingDeleteProductsConfirmation = false
    @State private var deletionValidationTask: Task<Void, Never>?
    @FocusState private var isSearchFocused: Bool

    // Export / import
    @State private var exportURL: URL?
    @State private var showingExportSheet = false
    @State private var showingExportOptions = false

    // Import prodotti (CSV semplice + Excel con analisi)
    @State private var showingImportOptions = false
    @State private var activeImportPickerKind: ImportPickerKind = .excelAnalysis
    @State private var showingImportPicker = false

    @State private var importError: String?
    
    // Risultato analisi import da Excel
    @State private var importAnalysisSession: ImportAnalysisSession?
    @State private var pendingFullImportContext: PendingFullImportContext?
    @StateObject private var importProgress = DatabaseImportProgressState()
    @State private var fullImportPrepareTask: Task<Void, Never>?
    @State private var fullImportPrepareTaskID: UUID?
    @State private var cancelledFullImportPrepareTaskID: UUID?
    @State private var fullImportResultPayload: FullImportResultPayload?
    @State private var deferredFullImportResultPayload: FullImportResultPayload?
    @State private var didPresentTask140UIAnalysis = false

    private struct FullImportResultView: View {
        let payload: FullImportResultPayload
        let onClose: () -> Void
        let onVerify: () -> Void

        private var symbolName: String {
            switch payload.kind {
            case .success:
                return "checkmark.circle.fill"
            case .error:
                return "xmark.octagon.fill"
            case .cancelled:
                return "slash.circle.fill"
            }
        }

        private var tint: SwiftUI.Color {
            switch payload.kind {
            case .success:
                return .green
            case .error:
                return .red
            case .cancelled:
                return .orange
            }
        }

        var body: some View {
            VStack(spacing: 20) {
                Image(systemName: symbolName)
                    .font(.system(size: 44))
                    .foregroundStyle(tint)
                    .padding(.top, 8)

                Text(payload.title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)

                if !payload.summary.isEmpty {
                    Text(payload.summary)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }

                if !payload.metrics.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(payload.metrics.enumerated()), id: \.element.id) { index, metric in
                            if index > 0 {
                                Divider()
                            }
                            HStack {
                                Text(metric.label)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(metric.value)
                                    .fontWeight(.semibold)
                                    .monospacedDigit()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                    .font(.body)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 4)
                }

                if !payload.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(payload.notes.enumerated()), id: \.offset) { _, note in
                            Text(note)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                }

                Button(action: onClose) {
                    Text(L("common.ok"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.top, 4)

                if case .success = payload.kind {
                    Button(L("storefront.import.verify"), action: onVerify)
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }

    /// Sotto-vista per alleggerire il type-checking di `importProgressOverlay` (Swift 6.2).
    private struct ImportProgressMaterialCard: View {
        @ObservedObject var importProgress: DatabaseImportProgressState
        var cardWidth: CGFloat
        var onCancel: () -> Void

        var body: some View {
            VStack(spacing: 14) {
                Text(importProgress.stageText.isEmpty ? L("database.progress.preparing") : importProgress.stageText)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                progressSection
                    .frame(maxWidth: .infinity)

                if importProgress.canCancelPreparation {
                    cancelSection
                }
            }
            .frame(width: cardWidth)
            .padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: Color.black.opacity(0.08), radius: 12, x: 0, y: 4)
        }

        @ViewBuilder
        private var progressSection: some View {
            if let progressFraction = importProgress.progressFraction {
                VStack(spacing: 6) {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                    Text("\(importProgress.processedCount) / \(importProgress.totalCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            } else {
                ProgressView()
                    .controlSize(.regular)
            }
        }

        private var cancelSection: some View {
            Button(L("common.cancel"), action: onCancel)
                .buttonStyle(.bordered)
                .controlSize(.regular)
        }
    }

    private struct ExportedProductRow {
        let barcode: String
        let itemNumber: String
        let productName: String
        let secondProductName: String
        let purchasePrice: Double?
        let retailPrice: Double?
        let oldPurchasePrice: Double?
        let oldRetailPrice: Double?
        let stockQuantity: Double?
        let supplierName: String
        let categoryName: String
    }

    private struct ExportedProductPriceSummary {
        let current: Double?
        let previous: Double?
    }

    private enum DatabaseSection: CaseIterable, Identifiable {
        case products
        case suppliers
        case categories

        var id: Self { self }

        var title: String {
            switch self {
            case .products:
                return L("database.tab.products")
            case .suppliers:
                return L("database.tab.suppliers")
            case .categories:
                return L("database.tab.categories")
            }
        }

        var addTitle: String {
            switch self {
            case .products:
                return L("product.title.new")
            case .suppliers:
                return L("database.entity.add_supplier")
            case .categories:
                return L("database.entity.add_category")
            }
        }
    }

    private enum ImportPickerKind {
        case csv
        case excelAnalysis
        case fullExcel

        var allowedContentTypes: [UTType] {
            switch self {
            case .csv:
                return [.commaSeparatedText, .plainText]
            case .excelAnalysis:
                return [.spreadsheet, .html]
            case .fullExcel:
                return [.spreadsheet]
            }
        }
    }

    private enum DatabaseNamedEntityKind {
        case supplier
        case category

        var catalogTextField: CatalogTextField {
            switch self {
            case .supplier:
                return .supplierName
            case .category:
                return .categoryName
            }
        }

        var entityKind: LocalPendingChangeEntityKind {
            switch self {
            case .supplier:
                return .supplier
            case .category:
                return .productCategory
            }
        }

        var title: String {
            switch self {
            case .supplier:
                return L("database.tab.suppliers")
            case .category:
                return L("database.tab.categories")
            }
        }

        var addTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.add_supplier")
            case .category:
                return L("database.entity.add_category")
            }
        }

        var editTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.edit_supplier")
            case .category:
                return L("database.entity.edit_category")
            }
        }

        var nameFieldTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.supplier_name")
            case .category:
                return L("database.entity.category_name")
            }
        }

        var deleteTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.delete_supplier_title")
            case .category:
                return L("database.entity.delete_category_title")
            }
        }

        var deleteButtonTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.delete_supplier")
            case .category:
                return L("database.entity.delete_category")
            }
        }

        var deleteInUseTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.delete_in_use_supplier_title")
            case .category:
                return L("database.entity.delete_in_use_category_title")
            }
        }

        var replaceExistingTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.replace_existing_supplier")
            case .category:
                return L("database.entity.replace_existing_category")
            }
        }

        var createReplacementTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.create_replacement_supplier")
            case .category:
                return L("database.entity.create_replacement_category")
            }
        }

        var removeAssignmentTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.remove_assignment_supplier")
            case .category:
                return L("database.entity.remove_assignment_category")
            }
        }

        var replacementPickerTitle: String {
            switch self {
            case .supplier:
                return L("database.entity.replacement_picker_supplier_title")
            case .category:
                return L("database.entity.replacement_picker_category_title")
            }
        }

        func deleteMessage(linkedProductCount: Int) -> String {
            switch self {
            case .supplier:
                return L("database.entity.delete_supplier_message", linkedProductCount)
            case .category:
                return L("database.entity.delete_category_message", linkedProductCount)
            }
        }

        func deleteInUseMessage(linkedProductCount: Int) -> String {
            switch self {
            case .supplier:
                return L("database.entity.delete_in_use_supplier_message", linkedProductCount)
            case .category:
                return L("database.entity.delete_in_use_category_message", linkedProductCount)
            }
        }

        func logicalKey(remoteID: UUID?, name: String) -> String {
            switch self {
            case .supplier:
                return LocalPendingChangeLogicalKey.supplier(remoteID: remoteID, name: name)
            case .category:
                return LocalPendingChangeLogicalKey.category(remoteID: remoteID, name: name)
            }
        }

        func fingerprintHash(name: String) -> String {
            switch self {
            case .supplier:
                return LocalPendingChangeLogicalKey.privacyHash(
                    ManualPushFingerprintNormalizer.supplier(name: name).canonicalString
                )
            case .category:
                return LocalPendingChangeLogicalKey.privacyHash(
                    ManualPushFingerprintNormalizer.category(name: name).canonicalString
                )
            }
        }
    }

    private struct DatabaseNamedEntityEditorPresentation: Identifiable {
        let id = UUID()
        let kind: DatabaseNamedEntityKind
        let supplier: Supplier?
        let category: ProductCategory?

        static func addSupplier() -> Self {
            Self(kind: .supplier, supplier: nil, category: nil)
        }

        static func editSupplier(_ supplier: Supplier) -> Self {
            Self(kind: .supplier, supplier: supplier, category: nil)
        }

        static func addCategory() -> Self {
            Self(kind: .category, supplier: nil, category: nil)
        }

        static func editCategory(_ category: ProductCategory) -> Self {
            Self(kind: .category, supplier: nil, category: category)
        }
    }

    private enum DatabaseNamedEntityDeleteSheet: Identifiable {
        case replaceExisting
        case createReplacement

        var id: String {
            switch self {
            case .replaceExisting:
                return "replace-existing"
            case .createReplacement:
                return "create-replacement"
            }
        }
    }

    private enum DatabaseNamedEntityReplacementTarget {
        case supplier(Supplier)
        case category(ProductCategory)
    }

    private struct DatabaseMetricPill: View {
        let title: String
        let value: String
        let systemImage: String

        var body: some View {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: systemImage)
                    .imageScale(.small)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                    Text(value)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .fixedSize(horizontal: true, vertical: true)
        }
    }

    private struct DatabaseInfoLabel: View {
        let systemImage: String
        let text: String
        var lineLimit: Int = 1
        var monospaced: Bool = false

        var body: some View {
            Label {
                if monospaced {
                    Text(text)
                        .font(.caption.monospaced())
                        .lineLimit(lineLimit)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(text)
                        .lineLimit(lineLimit)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: systemImage)
                    .imageScale(.small)
            }
        }
    }

    private struct DatabaseNamedEntityRow: View {
        let name: String
        @Environment(\.modelContext) private var context
        let relation: CatalogRelation
        let revision: UInt64
        @State private var count: Count?

        private struct Count {
            let relation: CatalogRelation
            let revision: UInt64
            let value: Int?
        }
        let systemImage: String
        let onOpen: () -> Void

        var body: some View {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        Group {
                            if let count, count.relation == relation, count.revision == revision {
                                Text(count.value.map { DatabaseView.linkedProductsText($0) } ?? L("inventory.home.error.loading_title"))
                            } else {
                                Text("…")
                            }
                        }
                            .task(id: revision) {
                                guard !Task.isCancelled else { return }
                                count = Count(relation: relation, revision: revision,
                                              value: try? relation.count(in: context))
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(L("database.entity.row_hint")))
        }
    }

    private struct DatabaseNamedEntityReplacementPickerView: View {
        @Environment(\.dismiss) private var dismiss

        let kind: DatabaseNamedEntityKind
        let suppliers: [Supplier]
        let categories: [ProductCategory]
        let onSelect: (DatabaseNamedEntityReplacementTarget) -> Void

        @State private var filter = ""

        private var filteredSuppliers: [Supplier] {
            let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return suppliers }

            return suppliers.filter {
                $0.name.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }

        private var filteredCategories: [ProductCategory] {
            let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return categories }

            return categories.filter {
                $0.name.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }

        var body: some View {
            List {
                Section {
                    TextField(L("database.entity.replacement_search"), text: $filter)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.search)
                        .accessibilityLabel(Text(L("database.entity.replacement_search")))
                }

                switch kind {
                case .supplier:
                    replacementSupplierRows
                case .category:
                    replacementCategoryRows
                }
            }
            .navigationTitle(kind.replacementPickerTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
            }
        }

        @ViewBuilder
        private var replacementSupplierRows: some View {
            if filteredSuppliers.isEmpty {
                Section {
                    ContentUnavailableView(
                        L("database.entity.replacement_empty"),
                        systemImage: "building.2"
                    )
                }
            } else {
                Section {
                    ForEach(filteredSuppliers) { supplier in
                        Button {
                            onSelect(.supplier(supplier))
                            dismiss()
                        } label: {
                            Label(supplier.name, systemImage: "building.2")
                        }
                    }
                }
            }
        }

        @ViewBuilder
        private var replacementCategoryRows: some View {
            if filteredCategories.isEmpty {
                Section {
                    ContentUnavailableView(
                        L("database.entity.replacement_empty"),
                        systemImage: "folder"
                    )
                }
            } else {
                Section {
                    ForEach(filteredCategories) { category in
                        Button {
                            onSelect(.category(category))
                            dismiss()
                        } label: {
                            Label(category.name, systemImage: "folder")
                        }
                    }
                }
            }
        }
    }

    private struct DatabaseNamedEntityReplacementCreateView: View {
        @Environment(\.dismiss) private var dismiss

        let kind: DatabaseNamedEntityKind
        let existingNames: [String]
        let onCreate: (String) -> Void

        @State private var name = ""
        @State private var validationMessage: String?

        private var trimmedName: String {
            CatalogTextPolicy.evaluate(name, for: kind.catalogTextField).value ?? ""
        }

        var body: some View {
            Form {
                if let validationMessage {
                    Section {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section {
                    TextField(kind.nameFieldTitle, text: $name)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .accessibilityLabel(Text(kind.nameFieldTitle))
                } footer: {
                    Text(L("database.entity.create_replacement_footer"))
                }
            }
            .navigationTitle(kind.createReplacementTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.save")) { save() }
                        .fontWeight(.semibold)
                }
            }
            .onChange(of: name) { _, _ in
                validationMessage = nil
            }
        }

        private func save() {
            if let reason = CatalogTextPolicy.evaluate(
                name,
                for: kind.catalogTextField
            ).rejectionReason {
                validationMessage = L(reason.localizationKey)
                return
            }
            guard !trimmedName.isEmpty else {
                validationMessage = L("database.entity.name_required")
                return
            }

            guard !existingNames.contains(where: {
                $0.compare(trimmedName, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }) else {
                validationMessage = L("database.entity.name_exists")
                return
            }

            onCreate(trimmedName)
            dismiss()
        }
    }

    private struct DatabaseNamedEntityEditorView: View {
        @Environment(\.modelContext) private var context
        @Environment(\.dismiss) private var dismiss

        let kind: DatabaseNamedEntityKind
        let supplier: Supplier?
        let category: ProductCategory?
        let suppliers: [Supplier]
        let categories: [ProductCategory]
        @State private var linkedCount: Int?
        @State private var deletion: CatalogRelation.Confirmation?
        let pendingOwnerUserID: UUID?
        private let initialName: String

        @State private var name: String
        @State private var validationMessage: String?
        @State private var showingDeleteConfirmation = false
        @State private var showingRemoveAssignmentConfirmation = false
        @State private var deleteSheet: DatabaseNamedEntityDeleteSheet?

        init(
            kind: DatabaseNamedEntityKind,
            supplier: Supplier?,
            category: ProductCategory?,
            suppliers: [Supplier],
            categories: [ProductCategory],
            pendingOwnerUserID: UUID?
        ) {
            self.kind = kind
            self.supplier = supplier
            self.category = category
            self.suppliers = suppliers
            self.categories = categories
            self.pendingOwnerUserID = pendingOwnerUserID

            let initialName: String
            switch kind {
            case .supplier:
                initialName = supplier?.name ?? ""
            case .category:
                initialName = category?.name ?? ""
            }
            self.initialName = initialName
            _name = State(initialValue: initialName)
        }

        private var isEditing: Bool {
            supplier != nil || category != nil
        }

        private var navigationTitle: String {
            isEditing ? kind.editTitle : kind.addTitle
        }

        private var trimmedName: String {
            CatalogTextPolicy.evaluate(name, for: kind.catalogTextField).value ?? ""
        }

        private var replacementSuppliers: [Supplier] {
            let currentID = supplier?.persistentModelID
            return suppliers.filter { existing in
                if let currentID, existing.persistentModelID == currentID {
                    return false
                }
                return true
            }
        }

        private var replacementCategories: [ProductCategory] {
            let currentID = category?.persistentModelID
            return categories.filter { existing in
                if let currentID, existing.persistentModelID == currentID {
                    return false
                }
                return true
            }
        }

        private var hasExistingReplacement: Bool {
            switch kind {
            case .supplier:
                return !replacementSuppliers.isEmpty
            case .category:
                return !replacementCategories.isEmpty
            }
        }

        private var existingReplacementNames: [String] {
            switch kind {
            case .supplier:
                return suppliers.map(\.name)
            case .category:
                return categories.map(\.name)
            }
        }

        private var relation: CatalogRelation? {
            if let supplier { return .supplier(supplier.persistentModelID) }
            if let category { return .category(category.persistentModelID) }
            return nil
        }

        private func refreshLinkedCount() {
            linkedCount = try? relation?.count(in: context)
        }

        private func confirmDeletion() {
            guard let relation else { return }
            do {
                deletion = try relation.confirmation(in: ModelContext(context.container), displayedCount: linkedCount)
                showingDeleteConfirmation = true
            } catch {
                deletion = nil
                refreshLinkedCount()
                validationMessage = L("database.entity.save_failed")
            }
        }

        var body: some View {
            Form {
                if let validationMessage {
                    Section {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section {
                    TextField(kind.nameFieldTitle, text: $name)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.done)
                        .accessibilityLabel(Text(kind.nameFieldTitle))
                }

                if isEditing {
                    Section {
                        LabeledContent(
                            L("database.entity.linked_products"),
                            value: linkedCount.map { DatabaseView.linkedProductsText($0) } ?? L("inventory.home.error.loading_title")
                        )
                    }

                    Section {
                        Button(role: .destructive) {
                            confirmDeletion()
                        } label: {
                            Label(kind.deleteButtonTitle, systemImage: "trash")
                        }
                        .disabled(linkedCount == nil)
                    } footer: {
                        Text(L("database.entity.delete_footer"))
                    }
                }
            }
            .onAppear { refreshLinkedCount() }
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
                .compactMap(DatabaseView.savedCatalogContainer).receive(on: DispatchQueue.main)) { changed in
                if changed == ObjectIdentifier(context.container) { refreshLinkedCount() }
            }
            .navigationTitle(navigationTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.save")) { save() }
                        .fontWeight(.semibold)
                }
            }
            .onChange(of: name) { _, _ in
                validationMessage = nil
            }
            .confirmationDialog(
                deletion?.count == 0 ? kind.deleteTitle : kind.deleteInUseTitle,
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                if deletion?.count == 0 {
                    Button(kind.deleteButtonTitle, role: .destructive) {
                        deleteEntity(replacement: nil)
                    }
                } else if deletion != nil {
                    if hasExistingReplacement {
                        Button(kind.replaceExistingTitle) {
                            deleteSheet = .replaceExisting
                        }
                    }
                    Button(kind.createReplacementTitle) {
                        deleteSheet = .createReplacement
                    }
                    Button(kind.removeAssignmentTitle, role: .destructive) {
                        showingRemoveAssignmentConfirmation = true
                    }
                }
                Button(L("common.cancel"), role: .cancel) { }
            } message: {
                if let linkedCount = deletion?.count {
                    Text(linkedCount == 0
                        ? kind.deleteMessage(linkedProductCount: linkedCount)
                        : kind.deleteInUseMessage(linkedProductCount: linkedCount))
                }
            }
            .confirmationDialog(
                kind.removeAssignmentTitle,
                isPresented: $showingRemoveAssignmentConfirmation,
                titleVisibility: .visible
            ) {
                Button(kind.deleteButtonTitle, role: .destructive) {
                    deleteEntity(replacement: nil)
                }
                Button(L("common.cancel"), role: .cancel) { }
            } message: {
                if let linkedCount = deletion?.count { Text(kind.deleteMessage(linkedProductCount: linkedCount)) }
            }
            .sheet(item: $deleteSheet) { sheet in
                NavigationStack {
                    switch sheet {
                    case .replaceExisting:
                        DatabaseNamedEntityReplacementPickerView(
                            kind: kind,
                            suppliers: replacementSuppliers,
                            categories: replacementCategories,
                            onSelect: { replacement in
                                deleteEntity(replacement: replacement)
                            }
                        )
                    case .createReplacement:
                        DatabaseNamedEntityReplacementCreateView(
                            kind: kind,
                            existingNames: existingReplacementNames,
                            onCreate: { replacementName in
                                createReplacementAndDelete(named: replacementName)
                            }
                        )
                    }
                }
            }
        }

        private func save() {
            if let reason = CatalogTextPolicy.evaluate(
                name,
                for: kind.catalogTextField
            ).rejectionReason {
                validationMessage = L(reason.localizationKey)
                return
            }
            guard !trimmedName.isEmpty else {
                validationMessage = L("database.entity.name_required")
                return
            }
            guard !hasDuplicateName(trimmedName) else {
                validationMessage = L("database.entity.name_exists")
                return
            }

            do {
                let supplierID = supplier?.persistentModelID
                let categoryID = category?.persistentModelID
                let didSave = try Task126OwnerStoreGate.withLocalMutationFence(
                    modelContainer: context.container,
                    ownerUserID: pendingOwnerUserID
                ) { freshContext in
                    guard !(try hasDuplicateNameInCurrentContext(
                        trimmedName,
                        currentID: supplierID ?? categoryID,
                        context: freshContext
                    )) else {
                        return false
                    }
                    let accumulator = LocalPendingChangeAccumulator(
                        context: freshContext,
                        ownerUserID: pendingOwnerUserID
                    )
                    switch kind {
                    case .supplier:
                        let freshSupplier = try supplierID.map {
                            try Task126OwnerStoreGate.requireLocalModel(
                                Supplier.self,
                                id: $0,
                                in: freshContext
                            )
                        }
                        try saveSupplier(
                            freshSupplier,
                            context: freshContext,
                            accumulator: accumulator
                        )
                    case .category:
                        let freshCategory = try categoryID.map {
                            try Task126OwnerStoreGate.requireLocalModel(
                                ProductCategory.self,
                                id: $0,
                                in: freshContext
                            )
                        }
                        try saveCategory(
                            freshCategory,
                            context: freshContext,
                            accumulator: accumulator
                        )
                    }
                    try freshContext.save()
                    return true
                }
                guard didSave else {
                    validationMessage = L("database.entity.name_exists")
                    return
                }
                dismiss()
            } catch {
                validationMessage = L("database.entity.save_failed")
            }
        }

        private func saveSupplier(
            _ supplier: Supplier?,
            context: ModelContext,
            accumulator: LocalPendingChangeAccumulator
        ) throws {
            if let supplier {
                guard supplier.remoteDeletedAt == nil else {
                    throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                }
                let oldName = supplier.name
                guard oldName == initialName else {
                    throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                }
                guard oldName != trimmedName else { return }
                let baselineHash = kind.fingerprintHash(name: oldName)
                supplier.name = trimmedName

                if !(try retargetLocalOnlyCreateChange(
                    oldName: oldName,
                    newName: trimmedName,
                    remoteID: supplier.remoteID,
                    context: context
                )) {
                    try accumulator.recordSupplierChange(
                        supplier: supplier,
                        operation: supplier.remoteID == nil ? .create : .update,
                        origin: .manualCatalogSave,
                        changedFields: ["name"],
                        baselineFingerprintHash: baselineHash
                    )
                }
            } else {
                let supplier = Supplier(name: trimmedName)
                context.insert(supplier)
                try accumulator.recordSupplierChange(
                    supplier: supplier,
                    operation: .create,
                    origin: .manualCatalogSave
                )
            }
        }

        private func saveCategory(
            _ category: ProductCategory?,
            context: ModelContext,
            accumulator: LocalPendingChangeAccumulator
        ) throws {
            if let category {
                guard category.remoteDeletedAt == nil else {
                    throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                }
                let oldName = category.name
                guard oldName == initialName else {
                    throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                }
                guard oldName != trimmedName else { return }
                let baselineHash = kind.fingerprintHash(name: oldName)
                category.name = trimmedName

                if !(try retargetLocalOnlyCreateChange(
                    oldName: oldName,
                    newName: trimmedName,
                    remoteID: category.remoteID,
                    context: context
                )) {
                    try accumulator.recordCategoryChange(
                        category: category,
                        operation: category.remoteID == nil ? .create : .update,
                        origin: .manualCatalogSave,
                        changedFields: ["name"],
                        baselineFingerprintHash: baselineHash
                    )
                }
            } else {
                let category = ProductCategory(name: trimmedName)
                context.insert(category)
                try accumulator.recordCategoryChange(
                    category: category,
                    operation: .create,
                    origin: .manualCatalogSave
                )
            }
        }

        private func deleteEntity(replacement: DatabaseNamedEntityReplacementTarget?) {
            let supplierID = supplier?.persistentModelID
            let categoryID = category?.persistentModelID
            let replacementSupplierID: PersistentIdentifier?
            let replacementCategoryID: PersistentIdentifier?
            if case .supplier(let replacementSupplier) = replacement {
                replacementSupplierID = replacementSupplier.persistentModelID
            } else {
                replacementSupplierID = nil
            }
            if case .category(let replacementCategory) = replacement {
                replacementCategoryID = replacementCategory.persistentModelID
            } else {
                replacementCategoryID = nil
            }
            do {
                try Task126OwnerStoreGate.withLocalMutationFence(
                    modelContainer: context.container,
                    ownerUserID: pendingOwnerUserID
                ) { freshContext in
                    let accumulator = LocalPendingChangeAccumulator(
                        context: freshContext,
                        ownerUserID: pendingOwnerUserID
                    )
                    switch kind {
                    case .supplier:
                        guard let supplierID else { return }
                        let supplier = try Task126OwnerStoreGate.requireLocalModel(
                            Supplier.self,
                            id: supplierID,
                            in: freshContext
                        )
                        guard supplier.remoteDeletedAt == nil,
                              supplier.name == initialName else {
                            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                        }
                        let baselineHash = kind.fingerprintHash(name: supplier.name)
                        let replacementSupplier = try replacementSupplierID.map {
                            try Task126OwnerStoreGate.requireLocalModel(
                                Supplier.self,
                                id: $0,
                                in: freshContext
                            )
                        }
                        guard replacementSupplier?.remoteDeletedAt == nil else {
                            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                        }
                        try reassignProductsFromSupplier(
                            supplier,
                            to: replacementSupplier,
                            accumulator: accumulator,
                            context: freshContext
                        )
                        try accumulator.recordSupplierChange(
                            supplier: supplier,
                            operation: .delete,
                            origin: .manualCatalogSave,
                            changedFields: ["tombstone"],
                            baselineFingerprintHash: baselineHash
                        )
                        freshContext.delete(supplier)
                    case .category:
                        guard let categoryID else { return }
                        let category = try Task126OwnerStoreGate.requireLocalModel(
                            ProductCategory.self,
                            id: categoryID,
                            in: freshContext
                        )
                        guard category.remoteDeletedAt == nil,
                              category.name == initialName else {
                            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                        }
                        let baselineHash = kind.fingerprintHash(name: category.name)
                        let replacementCategory = try replacementCategoryID.map {
                            try Task126OwnerStoreGate.requireLocalModel(
                                ProductCategory.self,
                                id: $0,
                                in: freshContext
                            )
                        }
                        guard replacementCategory?.remoteDeletedAt == nil else {
                            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                        }
                        try reassignProductsFromCategory(
                            category,
                            to: replacementCategory,
                            accumulator: accumulator,
                            context: freshContext
                        )
                        try accumulator.recordCategoryChange(
                            category: category,
                            operation: .delete,
                            origin: .manualCatalogSave,
                            changedFields: ["tombstone"],
                            baselineFingerprintHash: baselineHash
                        )
                        freshContext.delete(category)
                    }
                    try freshContext.save()
                }
                dismiss()
            } catch {
                deleteSheet = nil
                deletion = nil
                refreshLinkedCount()
                validationMessage = L("database.entity.save_failed")
            }
        }

        private func createReplacementAndDelete(named replacementName: String) {
            let supplierID = supplier?.persistentModelID
            let categoryID = category?.persistentModelID
            do {
                try Task126OwnerStoreGate.withLocalMutationFence(
                    modelContainer: context.container,
                    ownerUserID: pendingOwnerUserID
                ) { freshContext in
                    guard !(try hasDuplicateNameInCurrentContext(
                        replacementName,
                        currentID: nil,
                        context: freshContext
                    )) else {
                        throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                    }
                    let accumulator = LocalPendingChangeAccumulator(
                        context: freshContext,
                        ownerUserID: pendingOwnerUserID
                    )
                    switch kind {
                    case .supplier:
                        guard let supplierID else { return }
                        let supplier = try Task126OwnerStoreGate.requireLocalModel(
                            Supplier.self,
                            id: supplierID,
                            in: freshContext
                        )
                        guard supplier.remoteDeletedAt == nil,
                              supplier.name == initialName else {
                            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                        }
                        let replacement = Supplier(name: replacementName)
                        freshContext.insert(replacement)
                        try accumulator.recordSupplierChange(
                            supplier: replacement,
                            operation: .create,
                            origin: .manualCatalogSave
                        )
                        let baselineHash = kind.fingerprintHash(name: supplier.name)
                        try reassignProductsFromSupplier(
                            supplier,
                            to: replacement,
                            accumulator: accumulator,
                            context: freshContext
                        )
                        try accumulator.recordSupplierChange(
                            supplier: supplier,
                            operation: .delete,
                            origin: .manualCatalogSave,
                            changedFields: ["tombstone"],
                            baselineFingerprintHash: baselineHash
                        )
                        freshContext.delete(supplier)

                    case .category:
                        guard let categoryID else { return }
                        let category = try Task126OwnerStoreGate.requireLocalModel(
                            ProductCategory.self,
                            id: categoryID,
                            in: freshContext
                        )
                        guard category.remoteDeletedAt == nil,
                              category.name == initialName else {
                            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                        }
                        let replacement = ProductCategory(name: replacementName)
                        freshContext.insert(replacement)
                        try accumulator.recordCategoryChange(
                            category: replacement,
                            operation: .create,
                            origin: .manualCatalogSave
                        )
                        let baselineHash = kind.fingerprintHash(name: category.name)
                        try reassignProductsFromCategory(
                            category,
                            to: replacement,
                            accumulator: accumulator,
                            context: freshContext
                        )
                        try accumulator.recordCategoryChange(
                            category: category,
                            operation: .delete,
                            origin: .manualCatalogSave,
                            changedFields: ["tombstone"],
                            baselineFingerprintHash: baselineHash
                        )
                        freshContext.delete(category)
                    }
                    try freshContext.save()
                }
                dismiss()
            } catch {
                deleteSheet = nil
                deletion = nil
                refreshLinkedCount()
                validationMessage = L("database.entity.save_failed")
            }
        }

        private func reassignProductsFromSupplier(
            _ supplier: Supplier,
            to replacement: Supplier?,
            accumulator: LocalPendingChangeAccumulator,
            context: ModelContext
        ) throws {
            let relation = CatalogRelation.supplier(supplier.persistentModelID)
            for product in try relation.productsForReassignment(in: context, confirmation: deletion) {
                let baselineHash = LocalPendingChangeLogicalKey.productFingerprintHash(product)
                product.supplier = replacement
                try accumulator.recordProductChange(
                    product: product,
                    operation: .update,
                    origin: .manualCatalogSave,
                    changedFields: ["supplierName"],
                    baselineFingerprintHash: baselineHash
                )
            }
        }

        private func reassignProductsFromCategory(
            _ category: ProductCategory,
            to replacement: ProductCategory?,
            accumulator: LocalPendingChangeAccumulator,
            context: ModelContext
        ) throws {
            let relation = CatalogRelation.category(category.persistentModelID)
            for product in try relation.productsForReassignment(in: context, confirmation: deletion) {
                let baselineHash = LocalPendingChangeLogicalKey.productFingerprintHash(product)
                product.category = replacement
                try accumulator.recordProductChange(
                    product: product,
                    operation: .update,
                    origin: .manualCatalogSave,
                    changedFields: ["categoryName"],
                    baselineFingerprintHash: baselineHash
                )
            }
        }

        private func retargetLocalOnlyCreateChange(
            oldName: String,
            newName: String,
            remoteID: UUID?,
            context: ModelContext
        ) throws -> Bool {
            guard remoteID == nil else { return false }

            let oldKey = kind.logicalKey(remoteID: nil, name: oldName)
            let newKey = kind.logicalKey(remoteID: nil, name: newName)
            let entityKindRaw = kind.entityKind.rawValue
            let descriptor = FetchDescriptor<LocalPendingChange>(
                predicate: #Predicate {
                    $0.entityKindRaw == entityKindRaw && $0.logicalKey == oldKey
                }
            )
            let ownerRaw = pendingOwnerUserID?.uuidString.lowercased()
            let storeIdentity = pendingOwnerUserID.map {
                ShopContextSelection.localStoreIdentity(ownerUserID: $0)
            } ?? .anonymous

            guard let change = try context.fetch(descriptor).first(where: { candidate in
                let candidateStore = Task126OwnerStoreScope.normalizedStoreId(
                    candidate.storeId
                )
                let candidateLocalStore = Task126OwnerStoreScope.normalizedLocalStoreId(
                    candidate.localStoreId,
                    storeId: candidateStore
                )
                return candidate.operation == .create
                    && !candidate.status.isTerminal
                    && candidate.ownerUserID == ownerRaw
                    && candidate.storeId != nil
                    && candidateStore == storeIdentity.storeId
                    && candidate.localStoreId != nil
                    && candidateLocalStore == storeIdentity.localStoreId
                    && candidate.syncProtocolVersion == storeIdentity.syncProtocolVersion
                    && candidate.schemaVersion == storeIdentity.schemaVersion
                    && candidate.storeEpoch == storeIdentity.storeEpoch
            }) else {
                return false
            }

            change.logicalKey = newKey
            change.changedFields = ["name"]
            change.intendedFingerprintHash = kind.fingerprintHash(name: newName)
            change.updatedAt = Date()
            return true
        }

        private func hasDuplicateName(_ candidate: String) -> Bool {
            switch kind {
            case .supplier:
                let currentID = supplier?.persistentModelID
                return suppliers.contains { existing in
                    if let currentID, existing.persistentModelID == currentID {
                        return false
                    }
                    return existing.name.compare(candidate, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                }
            case .category:
                let currentID = category?.persistentModelID
                return categories.contains { existing in
                    if let currentID, existing.persistentModelID == currentID {
                        return false
                    }
                    return existing.name.compare(candidate, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                }
            }
        }

        private func hasDuplicateNameInCurrentContext(
            _ candidate: String,
            currentID: PersistentIdentifier?,
            context: ModelContext
        ) throws -> Bool {
            switch kind {
            case .supplier:
                return try context.fetch(FetchDescriptor<Supplier>()).contains { existing in
                    if let currentID, existing.persistentModelID == currentID {
                        return false
                    }
                    return existing.name.compare(
                        candidate,
                        options: [.caseInsensitive, .diacriticInsensitive]
                    ) == .orderedSame
                }
            case .category:
                return try context.fetch(FetchDescriptor<ProductCategory>()).contains { existing in
                    if let currentID, existing.persistentModelID == currentID {
                        return false
                    }
                    return existing.name.compare(
                        candidate,
                        options: [.caseInsensitive, .diacriticInsensitive]
                    ) == .orderedSame
                }
            }
        }
    }

    private struct DatabaseProductRow: View {
        let product: Product
        let imageScope: ProductImageScope?
        let storefrontScope: StorefrontScope?
        let onEdit: () -> Void
        let onHistory: () -> Void
        let saveFeedback: String?
        var b6LocalAccess: @MainActor () -> Bool = { false }

        private var hasMetrics: Bool {
            product.purchasePrice != nil || product.retailPrice != nil || product.stockQuantity != nil
        }

        private var hasMetadata: Bool {
            hasText(product.supplier?.name) || hasText(product.category?.name)
        }

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                ProductImageRemoteView(
                    scope: imageScope,
                    productID: product.remoteID,
                    versionID: product.primaryImageVersionID,
                    variant: .thumb
                )
                .frame(width: 72, height: 72)

                VStack(alignment: .leading, spacing: 8) {
                    titleBlock
                    if let saveFeedback {
                        Text(saveFeedback)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    metricsBlock

                    identityLabels

                    StorefrontProductRowSummary(
                        productID: product.remoteID,
                        scope: storefrontScope
                    )

                    if hasMetadata {
                        metadataLabels
                    }
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: Text(L("common.edit"))) {
                onEdit()
            }
            .onTapGesture(perform: onEdit)
            .task145B6Render(.entity(id: product.remoteID, kinds: ["create", "update"],
                route: "database.products", visibleFields: b6VisibleFields), validate: b6LocalAccess)
        }

        // Same strings supplied to this row's Text/labels; no model fetch or body proof.
        private var b6VisibleFields: [String: String] {
            var fields = ["barcode": product.barcode,
                "productName": product.productName ?? L("product.no_name")]
            if let item = product.itemNumber, !item.isEmpty { fields["itemNumber"] = item }
            if let second = product.secondProductName, !second.isEmpty { fields["secondProductName"] = second }
            if let value = product.purchasePrice { fields["purchasePrice"] = formatCLPMoney(value) }
            if let value = product.retailPrice { fields["retailPrice"] = formatCLPMoney(value) }
            if let value = product.stockQuantity { fields["stockQuantity"] = Self.formatQuantity(value) }
            if let value = product.supplier?.name, !value.isEmpty { fields["supplierName"] = value }
            if let value = product.category?.name, !value.isEmpty { fields["categoryName"] = value }
            return fields
        }

        private var titleBlock: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(product.productName ?? L("product.no_name"))
                    .font(.headline)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                if let second = product.secondProductName,
                   !second.isEmpty {
                    Text(second)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }

        @ViewBuilder
        private var metricsBlock: some View {
            if hasMetrics {
                let pills = metricPills
                let history = historyButton
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 6) {
                        pills
                        history
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                pills
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                pills
                            }
                        }
                        history
                    }
                }
            } else {
                // With no metric pills both adaptive alternatives contain
                // the same History button, so there is only one layout to build.
                historyButton
            }
        }

        @ViewBuilder
        private var metricPills: some View {
            if let purchase = product.purchasePrice {
                DatabaseMetricPill(
                    title: L("product.history.purchase"),
                    value: formatCLPMoney(purchase),
                    systemImage: "cart"
                )
            }

            if let retail = product.retailPrice {
                DatabaseMetricPill(
                    title: L("product.history.retail"),
                    value: formatCLPMoney(retail),
                    systemImage: "tag"
                )
            }

            if let qty = product.stockQuantity {
                DatabaseMetricPill(
                    title: L("database.row.stock_label"),
                    value: Self.formatQuantity(qty),
                    systemImage: qty == 0 ? "exclamationmark.circle" : "shippingbox"
                )
            }
        }

        private var identityLabels: some View {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                DatabaseInfoLabel(systemImage: "barcode", text: product.barcode, monospaced: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)

                if let item = product.itemNumber,
                   !item.isEmpty {
                    DatabaseInfoLabel(systemImage: "number", text: item, monospaced: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(1)
                }
            }
            .foregroundStyle(.secondary)
        }

        private var metadataLabels: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    metadataLabelViews(lineLimit: 1)
                }

                VStack(alignment: .leading, spacing: 4) {
                    metadataLabelViews(lineLimit: 2)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }

        @ViewBuilder
        private func metadataLabelViews(lineLimit: Int) -> some View {
            if let supplierName = product.supplier?.name,
               !supplierName.isEmpty {
                DatabaseInfoLabel(
                    systemImage: "building.2",
                    text: supplierName,
                    lineLimit: lineLimit
                )
            }

            if let categoryName = product.category?.name,
               !categoryName.isEmpty {
                DatabaseInfoLabel(
                    systemImage: "folder",
                    text: categoryName,
                    lineLimit: lineLimit
                )
            }
        }

        private var historyButton: some View {
            Button(action: onHistory) {
                HStack(spacing: 5) {
                    Image(systemName: "clock.arrow.circlepath")
                        .imageScale(.small)

                    Text(L("product.history.title"))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                }
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44, alignment: .center)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .accessibilityLabel(Text(L("product.history.title")))
        }

        private func hasText(_ text: String?) -> Bool {
            guard let text else { return false }
            return !text.isEmpty
        }

        private static func formatQuantity(_ value: Double) -> String {
            if value.rounded() == value {
                return String(Int(value))
            } else {
                let formatter = NumberFormatter()
                formatter.locale = appLocale()
                formatter.minimumFractionDigits = 0
                formatter.maximumFractionDigits = 3
                formatter.usesGroupingSeparator = false
                return formatter.string(from: value as NSNumber) ?? String(value)
            }
        }
    }

    // La scheda Prodotti non apre le anagrafiche. L'editor e il selettore
    // conservano tutti i nomi del solo tipo richiesto per sostituzioni e duplicati.
    private struct SupplierNames<Content: View>: View {
        @Query(sort: \Supplier.name, order: .forward) private var names: [Supplier]
        let content: ([Supplier]) -> Content
        init(@ViewBuilder content: @escaping ([Supplier]) -> Content) { self.content = content }
        var body: some View { content(names) }
    }

    private struct CategoryNames<Content: View>: View {
        @Query(sort: \ProductCategory.name, order: .forward) private var names: [ProductCategory]
        let content: ([ProductCategory]) -> Content
        init(@ViewBuilder content: @escaping ([ProductCategory]) -> Content) { self.content = content }
        var body: some View { content(names) }
    }

    private var resolvedLanguageCode: String {
        Bundle.resolvedLanguageCode(for: appLanguage)
    }

    private var activeSearchText: Binding<String> {
        Binding(
            get: {
                selectedDatabaseSection == .products ? barcodeFilter : namedEntityFilter
            },
            set: { newValue in
                if selectedDatabaseSection == .products {
                    #if DEBUG
                    if newValue == Task145PerformanceConfiguration.targetBarcode {
                        Task144RootObservation.performanceMark("searchInputComplete", facts: "actual-binding-complete")
                    }
                    if newValue == "T20-000" {
                        Task144RootObservation.performanceMark("searchBroadInputComplete", facts: "actual-binding-complete;broad-fixed-prefix")
                    }
                    #endif
                    if !barcodeFilter.utf8.elementsEqual(newValue.utf8) {
                        setCatalogSearch(.init(text: newValue, exact: nil))
                    }
                } else {
                    namedEntityFilter = newValue
                }
            }
        )
    }

    private var activeSearchPlaceholder: String {
        switch selectedDatabaseSection {
        case .products:
            return L("database.search_placeholder")
        case .suppliers:
            return L("database.search.suppliers_placeholder")
        case .categories:
            return L("database.search.categories_placeholder")
        }
    }

    private var activeSearchIsEmpty: Bool {
        switch selectedDatabaseSection {
        case .products:
            return barcodeFilter.isEmpty
        case .suppliers, .categories:
            return namedEntityFilter.isEmpty
        }
    }

    private var databaseHeader: some View {
        VStack(spacing: 10) {
            Picker(L("database.title"), selection: $selectedDatabaseSection) {
                ForEach(DatabaseSection.allCases) { section in
                    Text(section.title).tag(section)
                }
                .id(resolvedLanguageCode)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel(L("database.title"))

            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)

                    TextField(activeSearchPlaceholder, text: activeSearchText)
                        .textInputAutocapitalization(selectedDatabaseSection == .products ? .never : .words)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($isSearchFocused)
                        .accessibilityLabel(activeSearchPlaceholder)
                        .accessibilityIdentifier("task144.database.search")
                        .task145B6DeletionQueryControl(barcodeFilter, validate: {
                            selectedDatabaseSection == .products && storefrontFilter == .all
                                && isCurrentModelGeneration && Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                                    modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
                        })

                    if !activeSearchIsEmpty {
                        Button {
                            clearActiveSearch()
                        } label: {
                            Label(L("database.search.clear"), systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(L("database.search.clear"))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(minHeight: 44)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if selectedDatabaseSection == .products {
                    Button {
                        guard isCurrentModelGeneration, localReadIsAllowed(.catalog) else { return }
                        catalogScan = nil
                        cameraScan = .init(scope: .init(context, owner: currentPendingOwnerUserID))
                    } label: {
                        Label(L("database.action.scan"), systemImage: "camera.viewfinder")
                            .labelStyle(.iconOnly)
                            .font(.body.weight(.semibold))
                            .frame(width: 48, height: 44)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .disabled(importProgress.isRunning || isFirstSnapshotPreparing)
                    .opacity(importProgress.isRunning ? 0.45 : 1)
                    .accessibilityLabel(L("database.action.scan"))
                }
            }

            if selectedDatabaseSection == .products {
                StorefrontFilterBar(selection: $storefrontFilter)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(Color(.systemGroupedBackground))
    }

    // Keep the search and its cursor reset in the same mutation. A reset
    // in onChange used to cancel a second task for each character.
    private func setCatalogSearch(_ value: CatalogSearch, restoring: Bool = false) {
        guard catalogSearch != value else { return }
        invalidateCatalog(reset: !restoring)
        catalogSearch = value
    }

    private func clearActiveSearch() {
        switch selectedDatabaseSection {
        case .products:
            setCatalogSearch(.init(text: "", exact: nil))
        case .suppliers, .categories:
            namedEntityFilter = ""
        }
    }

    private func entityNameMatches(_ name: String, filter: String) -> Bool {
        name.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private func focusSearchAfterScannerFallback() {
        scannerFallbackFocusTask?.cancel()
        scannerFallbackFocusTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, !showScanner else { return }
            isSearchFocused = true
        }
    }

    private var databaseEmptyState: some View {
        ContentUnavailableView {
            Label(L("database.empty.title"), systemImage: "shippingbox")
        } description: {
            Text(L("database.empty.body"))
        } actions: {
            Button {
                pendingBarcodeForNewProduct = nil
                showAddSheet = true
            } label: {
                Label(L("product.title.new"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var filteredProductsEmptyState: some View {
        ContentUnavailableView {
            Label(L("database.empty.filtered_title"), systemImage: "line.3.horizontal.decrease.circle")
        } description: {
            Text(L("database.empty.filtered_body"))
        } actions: {
                Button {
                    setCatalogSearch(.init(text: "", exact: nil))
                    storefrontFilter = .all
                } label: {
                Label(L("database.search.clear"), systemImage: "xmark.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    @ViewBuilder
    private var databaseContent: some View {
        if isFirstSnapshotPreparing {
            CatalogPreviewView(transfer: { position in
                guard isCurrentModelGeneration, isFirstSnapshotPreparing else { return }
                localPresentation?.rememberCatalogPosition(position, presentationID: mountedPresentationID)
            })
        } else { switch selectedDatabaseSection {
        case .products:
            productsContent
        case .suppliers:
            SupplierNames { suppliersContent($0) }
        case .categories:
            CategoryNames { categoriesContent($0) }
        } }
    }

    private var pageRequest: PageRequest {
        let allowed: Set<UUID>? = switch storefrontFilter {
        case .all: nil
        case .conflict: storefrontAuthoringStore.conflictedProductIDs
        default: storefrontAuthoringStore.filteredProductIDs
        }
        let scope = CatalogPageScope(access: .init(context, owner: currentPendingOwnerUserID),
                                     qualification: generationController.localBodyQualificationRevision)
        return PageRequest(scope: scope,
                           filter: .init(barcodeFilter, allowed: allowed, exact: catalogSearch.exact),
                           revision: catalogRevision, window: catalogWindow,
                           presentation: generationController.presentationID)
    }

    private func invalidateCatalog(reset: Bool) {
        catalogRevision &+= 1
        catalogReadError = nil
        if reset {
            productScrollAnchor = nil
            shiftingAnchor = nil
            restoredAnchor = nil
            catalogWindow = CatalogWindow()
            catalogPage = nil
        }
    }

    @ViewBuilder
    private var productsContent: some View {
        let request = pageRequest
        Group {
            if catalogReadError == request {
                Button(L("catalog.scan.failed")) { invalidateCatalog(reset: false) }
            } else if let page = displayedProducts(request) {
                productResults(page)
            } else {
                ProgressView()
            }
        }
        // A save and a qualification change can land in the same frame.
        // SwiftUI may schedule the task with the earlier closure. Read the
        // live request on entry, then fence every result against that request.
        .task(id: request) {
            guard !Task.isCancelled, isCurrentModelGeneration else { return }
            await updateCatalog(pageRequest)
        }
    }

    // Keep a single List across the transition from the initial @Query
    // to the paged reader so SwiftUI retains the visible row identities.
    private func displayedProducts(_ request: PageRequest) -> DisplayedPage? {
        if request.filter.unrestricted && request.window == CatalogWindow() { return firstPage(request) }
        guard let page = catalogPage, page.hasOnlyActiveRows, page.request.filter == request.filter,
              page.request.presentation == request.presentation, page.request.scope == request.scope else { return nil }
        return page
    }

    nonisolated private static func savedCatalogContainer(_ note: Notification) -> ObjectIdentifier? {
        (note.object as? ModelContext).map { ObjectIdentifier($0.container) }
    }

    private func firstPage(_ request: PageRequest) -> DisplayedPage {
        let rows = firstCatalogRows
        let hasNext = rows.count > CatalogWindow.step
        var total: Int? = hasNext ? nil : rows.count
        #if DEBUG
        if hasNext, Task145PerformanceConfiguration.measures {
            total = try? context.fetchCount(CatalogWindow.active)
        }
        #endif
        return DisplayedPage(request: request, rows: Array(rows.prefix(CatalogWindow.step)),
                             next: hasNext, total: total)
    }

    private func updateCatalog(_ request: PageRequest) async {
        guard request != catalogReadError else { return }
        let prior = catalogPage
        let restore = prior == nil || prior?.request.revision != request.revision
            || prior?.request.scope != request.scope
        let anchor = restoredAnchor ?? (restore ? productScrollAnchor : nil)
        if request.filter.unrestricted && request.window == CatalogWindow() && anchor == nil { return }
        if prior?.request == request, prior?.hasOnlyActiveRows == true, restoredAnchor == nil { return }
        func current() -> Bool {
            guard !Task.isCancelled && isCurrentModelGeneration else { return false }
            // Anche una revoca avvenuta prima della notifica della vista annulla la pubblicazione.
            let latest = pageRequest
            if request.scope != latest.scope {
                if request.revision == latest.revision { invalidateCatalog(reset: false) }
                return false
            }
            guard request == latest else { return false }
            guard localReadIsAllowed(.catalog) else {
                // A denied read has finished. Never leave a spinner waiting
                // for a task that already returned or publish its old rows.
                catalogReadError = request
                return false
            }
            return true
        }
        do {
            if request.filter.exact == nil && !request.filter.term.isEmpty && prior?.request.filter.term != request.filter.term {
                try await Task.sleep(for: .milliseconds(75))
            }
            guard current() else { return }
            let cursor: CatalogWindow.Continuation?
            if let prior, prior.request.scope == request.scope,
               prior.request.presentation == request.presentation, prior.request.revision == request.revision,
               prior.request.filter == request.filter, prior.hasOnlyActiveRows {
                cursor = prior.continuation
            } else {
                cursor = nil
            }
            let page = try await request.window.read(container: context.container, filter: request.filter,
                                                     anchor: anchor, resuming: cursor)
            guard current() else { return }
            if page.codes.isEmpty && request.window.offset > 0 {
                restoredAnchor = nil
                productScrollAnchor = nil
                shiftingAnchor = nil
                catalogWindow.offset = max(0, (page.total ?? request.window.offset) - request.window.limit)
                return
            }
            let resolved = try page.resolve(in: context)
            guard current() else { return }
            guard resolved.allSatisfy(request.filter.includes) else { throw CatalogWindow.Issue.changed }
            restoredAnchor = nil
            if let anchor, resolved.contains(where: { $0.databaseRowID == anchor }) { productScrollAnchor = anchor }
            catalogWindow = page.window
            catalogPage = DisplayedPage(request: pageRequest, rows: resolved, next: page.hasNext,
                                        total: page.total, continuation: page.continuation)
        } catch {
            if current() { catalogReadError = request }
        }
    }

    /// La ricerca per sottostringa copre anche fornitore e categoria.
    /// Una sequenza di cifre ASCII rimane invariata dopo la conversione in minuscolo.
    /// La verifica letterale dell'intero termine segue la preselezione.
    nonisolated static func searchCandidates(for query: String) -> FetchDescriptor<Product>? {
        let fragments = query.utf8.split { !(48...57).contains($0) }
        guard let digits = fragments.max(by: { $0.count < $1.count }), digits.count >= 3 else { return nil }
        let fragment = String(decoding: digits, as: UTF8.self)
        return CatalogWindow.candidates(fragment)
    }

    @ViewBuilder
    private func productResults(_ value: @autoclosure () -> DisplayedPage) -> some View {
        #if DEBUG
        let _ = Task144RootObservation.recordCachedCatalogRowStage("products-query-entry")
        #endif
        let page = value()
        let visibleProducts = page.rows
        #if DEBUG
        let _ = recordCatalogTotal(page)
        #endif
        #if DEBUG
        let _ = Task144RootObservation.recordCachedCatalogRowStage(visibleProducts.isEmpty
            ? "products-query-returned-empty" : "products-query-returned-visible-products")
        #endif
        if visibleProducts.isEmpty && firstCatalogRows.isEmpty {
            databaseEmptyState
                .task145B6Render(.deletion(query: barcodeFilter, emptyMessage: L("database.empty.title")),
                    validate: { b6ExactEmptyQueryIsCurrent(page) })
        } else if visibleProducts.isEmpty {
            filteredProductsEmptyState
                .task145B6Render(.deletion(query: barcodeFilter, emptyMessage: L("database.empty.filtered_title")),
                    validate: { b6ExactEmptyQueryIsCurrent(page) })
        } else {
            ScrollViewReader { reader in
                pagedProductList(page, reader: reader)
            }
        }
    }

    private func pagedProductList(_ page: DisplayedPage, reader: ScrollViewProxy) -> some View {
        let visibleProducts = page.rows
        let rowImageScope = imageScope
        let rowStorefrontScope = storefrontScope
        return List {
            // The unique barcode is also the scroll anchor. Give List the IDs
            // directly so it needn't construct every row to discover them.
            ForEach(visibleProducts, id: \.databaseRowID) { (product: Product) in
                VStack(alignment: .leading, spacing: 0) {
                    DatabaseProductRow(
                        product: product,
                        imageScope: rowImageScope,
                        storefrontScope: rowStorefrontScope,
                        onEdit: {
                            #if DEBUG
                            Task144RootObservation.performanceAction("editor")
                            #endif
                            productToEdit = product
                        },
                        onHistory: {
                            productForHistory = product
                        },
                        saveFeedback: savedProductFeedback(for: product),
                        b6LocalAccess: {
                            isCurrentModelGeneration && Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                                modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
                        }
                    )
                    .task145PerformanceRender("dataRender", qualifies: product.barcode == "T20-000001", validate: {
                        Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
                    })
                    #if DEBUG
                    .background {
                        if Task144RootObservation.observesCachedCatalogCosts,
                           product.barcode == "LOCAL-ROOT" {
                            Task145PerformanceRenderBoundary(event: "task146.cached-catalog", qualifies: true,
                                validate: {
                                    isCurrentModelGeneration && Task126OwnerStoreGate.permitsSameScopeLocalRead(
                                        .catalog, modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
                                }, onRendered: {
                                    Task144RootObservation.recordCachedCatalogRender()
                                    Task144LocalAvailabilityRootFixture.current?.showCachedCatalogDiagnosticsAfterRender()
                                })
                        }
                    }
                    #endif
                    .task145PerformanceRender("searchBroadRender", qualifies: barcodeFilter == "T20-000" && product.barcode == "T20-000001",
                        facts: product.productName ?? "")
                    .task145PerformanceRender("searchRender", qualifies: barcodeFilter == "T20-020000" && product.barcode == "T20-020000",
                        facts: product.productName ?? "")
                    .task145PerformanceRender("saveRender", qualifies: product.barcode == "T20-020000"
                        && task145PerformanceSaveMatches(product.productName) && savedProductFeedback(for: product) != nil,
                        facts: product.productName ?? "", validate: { productToEdit == nil })
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                .onAppear {
                    // Advancing changes pageRequest synchronously. Other
                    // appearances from this page cannot start another read.
                    guard page.next, shiftingAnchor == nil,
                          CatalogWindow.approachesEnd(product.databaseRowID, in: visibleProducts, by: \.databaseRowID),
                          page.request == pageRequest else { return }
                    if catalogWindow.limit == CatalogWindow.maximum { shiftingAnchor = product.databaseRowID }
                    catalogPage = page
                    catalogWindow.forward()
                }
            }
            .onDelete { offsets in
                deleteProducts(at: offsets, page: page)
            }
            if storefrontFilter != .all,
               storefrontFilter != .conflict,
               storefrontAuthoringStore.filterHasNextPage {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
                .task {
                    guard let storefrontScope else { return }
                    storefrontAuthoringStore.loadNextFilterPage(scope: storefrontScope)
                }
            }
        }
        .id("database-products-\(resolvedLanguageCode)")
        .listStyle(.insetGrouped)
        .contentMargins(.top, 6, for: .scrollContent)
        .contentMargins(.bottom, 12, for: .scrollContent)
        .scrollPosition(id: $productScrollAnchor)
        .onChange(of: page.request, initial: true) { _, _ in
            // A retry can remount the List, or a revision can resolve to
            // the same window. Consume the anchor only on the current page.
            // List can pin itself to the bottom when the first 20 rows
            // disappear. Restore a real row from the overlap before allowing
            // another boundary to request data.
            guard let anchor = shiftingAnchor, page.request == pageRequest else { return }
            if visibleProducts.contains(where: { $0.databaseRowID == anchor }) {
                reader.scrollTo(anchor, anchor: .center)
            }
            shiftingAnchor = nil
        }
        .onChange(of: productScrollAnchor) { _, anchor in
            guard let anchor, shiftingAnchor == nil, page.request == pageRequest, catalogWindow.offset > 0,
                  visibleProducts.prefix(5).contains(where: { $0.databaseRowID == anchor }) else { return }
            shiftingAnchor = anchor
            catalogWindow.backward()
        }
    }

    #if DEBUG
    private func recordCatalogTotal(_ page: DisplayedPage) {
        guard page.request == pageRequest, storefrontFilter == .all, let count = page.total else { return }
        Task144RootObservation.performanceQueryResult(query: barcodeFilter.trimmingCharacters(in: .whitespacesAndNewlines),
                                                      count: count)
    }
    #endif

    private func b6ExactEmptyQueryIsCurrent(_ page: DisplayedPage) -> Bool {
        // Existing @Query/filter output only. Never fetch or refresh to manufacture absence.
        !isFirstSnapshotPreparing && selectedDatabaseSection == .products && storefrontFilter == .all
            && !barcodeFilter.isEmpty && page.request == pageRequest && page.rows.isEmpty
            && page.total == 0 && isCurrentModelGeneration
            && Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
    }

    @ViewBuilder
    private func suppliersContent(_ suppliers: [Supplier]) -> some View {
        let trimmed = namedEntityFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredSuppliers = trimmed.isEmpty ? suppliers : suppliers.filter { entityNameMatches($0.name, filter: trimmed) }
        if suppliers.isEmpty {
            namedEntityEmptyState(kind: .supplier, isFiltered: false)
        } else if filteredSuppliers.isEmpty {
            namedEntityEmptyState(kind: .supplier, isFiltered: true)
        } else {
            List {
                ForEach(filteredSuppliers) { supplier in
                    DatabaseNamedEntityRow(
                        name: supplier.name,
                        relation: .supplier(supplier.persistentModelID), revision: catalogRevision,
                        systemImage: "building.2"
                    ) {
                        namedEntityEditor = .editSupplier(supplier)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                }
            }
            .id("database-suppliers-\(resolvedLanguageCode)")
            .listStyle(.insetGrouped)
            .contentMargins(.top, 6, for: .scrollContent)
            .contentMargins(.bottom, 12, for: .scrollContent)
        }
    }

    @ViewBuilder
    private func categoriesContent(_ categories: [ProductCategory]) -> some View {
        let trimmed = namedEntityFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredCategories = trimmed.isEmpty ? categories : categories.filter { entityNameMatches($0.name, filter: trimmed) }
        if categories.isEmpty {
            namedEntityEmptyState(kind: .category, isFiltered: false)
        } else if filteredCategories.isEmpty {
            namedEntityEmptyState(kind: .category, isFiltered: true)
        } else {
            List {
                ForEach(filteredCategories) { category in
                    DatabaseNamedEntityRow(
                        name: category.name,
                        relation: .category(category.persistentModelID), revision: catalogRevision,
                        systemImage: "folder"
                    ) {
                        namedEntityEditor = .editCategory(category)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                }
            }
            .id("database-categories-\(resolvedLanguageCode)")
            .listStyle(.insetGrouped)
            .contentMargins(.top, 6, for: .scrollContent)
            .contentMargins(.bottom, 12, for: .scrollContent)
        }
    }

    private func namedEntityEmptyState(kind: DatabaseNamedEntityKind, isFiltered: Bool) -> some View {
        let title: String
        let body: String
        let icon: String

        switch (kind, isFiltered) {
        case (.supplier, false):
            title = L("database.entity.suppliers_empty_title")
            body = L("database.entity.suppliers_empty_body")
            icon = "building.2"
        case (.supplier, true):
            title = L("database.entity.suppliers_filtered_title")
            body = L("database.entity.suppliers_filtered_body")
            icon = "line.3.horizontal.decrease.circle"
        case (.category, false):
            title = L("database.entity.categories_empty_title")
            body = L("database.entity.categories_empty_body")
            icon = "folder"
        case (.category, true):
            title = L("database.entity.categories_filtered_title")
            body = L("database.entity.categories_filtered_body")
            icon = "line.3.horizontal.decrease.circle"
        }

        return ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(body)
        } actions: {
            if isFiltered {
                Button {
                    namedEntityFilter = ""
                } label: {
                    Label(L("database.search.clear"), systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                Button {
                    presentAdd(kind: kind)
                } label: {
                    Label(kind.addTitle, systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private static func linkedProductsText(_ count: Int) -> String {
        L("database.entity.linked_products_count", count)
    }

    private func presentAdd(kind: DatabaseNamedEntityKind) {
        switch kind {
        case .supplier:
            namedEntityEditor = .addSupplier()
        case .category:
            namedEntityEditor = .addCategory()
        }
    }

    private func presentAddForSelectedSection() {
        switch selectedDatabaseSection {
        case .products:
            pendingBarcodeForNewProduct = nil
            showAddSheet = true
        case .suppliers:
            namedEntityEditor = .addSupplier()
        case .categories:
            namedEntityEditor = .addCategory()
        }
    }

    var body: some View {
        #if DEBUG
        let cost = Task144RootObservation.beginCachedCatalogBodyObservation("database-body-inclusive")
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("database-body-inclusive", startedAt: cost) }
        #endif
        return Group {
            if isCurrentModelGeneration {
                // Keep the large toolbar/sheet composition's metadata behind
                // this stable boundary; Database state and navigation stay owned here.
                AnyView(activeDatabase)
            }
        }
    }

    private var databaseRootSurface: some View {
        ZStack {
            VStack(spacing: 0) {
                if !isFirstSnapshotPreparing { databaseHeader }
                if let conflictNavigationMessage {
                    Label(conflictNavigationMessage, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                        .accessibilityIdentifier("task145.product.resolution.navigation-message")
                }
                if unresolvedProductDraft != nil {
                    Button(L("product.review.action")) { showsUnresolvedProductDraft = true }
                        .accessibilityIdentifier("task145.product.unresolved.open")
                }
                databaseContent
            }
            .background(Color(.systemGroupedBackground))
            .disabled(importProgress.isRunning)

            if importProgress.showsOverlay {
                importProgressOverlay
            }

        }
        .accessibilityIdentifier("task140.database.root")
        .background {
            if let receipt = savedProductReceipt, receipt.matches(generationController.activeManifest) {
                SavedProductReceiptReadback(receipt: receipt, container: context.container) {
                    guard !Task.isCancelled, isCurrentModelGeneration, savedProductReceipt == receipt,
                          receipt.matches(generationController.activeManifest),
                          currentPendingOwnerUserID.map(AccountBindingStore.accountHash(for:)) == receipt.accountHash,
                          Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: context.container,
                            ownerUserID: currentPendingOwnerUserID) else { return }
                    let ids = Array(receipt.intents.prefix(5).map(\.changeID))
                    var request = FetchDescriptor<LocalPendingChange>(predicate: #Predicate { ids.contains($0.changeID) })
                    request.fetchLimit = 6 // Duplicate/extra IDs fail the exact readback.
                    let readContext = ModelContext(context.container)
                    guard let changes = try? readContext.fetch(request) else { return }
                    let readback = receipt.readback(by: changes)
                    if savedProductReadback != readback { savedProductReadback = readback }
                }
            }
        }
        // Anche la sezione Fornitori o Categorie può essere aperta al
        // momento del salvataggio. La revisione riguarda tutto il catalogo.
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
            .compactMap(Self.savedCatalogContainer).receive(on: DispatchQueue.main)) { changed in
            if changed == ObjectIdentifier(context.container) { invalidateCatalog(reset: false) }
        }
        .onReceive(localPresentation?.objectWillChange ?? ObservableObjectPublisher()) { _ in
            restoreSavedProductReceipt()
            routePersistedCatalogConflictReview()
        }
    }

    // Keep progress observation local to the image consumers. Scope changes
    // still drive the task, with live authorization read at execution time.
    private struct ActivateProductImages: ViewModifier {
        @EnvironmentObject private var images: ProductImageStore
        let scope: ProductImageScope?
        let activate: @MainActor (ProductImageStore) -> Void

        func body(content: Content) -> some View {
            content.task(id: scope) { activate(images) }
        }
    }

    private var activeDatabase: some View {
        #if DEBUG
        Task144RootObservation.recordCachedCatalogPhase("database-construction-entry")
        defer { Task144RootObservation.recordCachedCatalogPhase("database-construction-return") }
        #endif
        return databaseRootSurface
        .navigationTitle(L("database.title"))
        .onAppear {
            restoreLocalPresentation()
            routePersistedCatalogConflictReview()
            #if DEBUG
            if let run = ProcessInfo.processInfo.environment["TASK141_DATABASE_APPEARANCE"],
               UUID(uuidString: run) != nil,
               run == ProcessInfo.processInfo.environment["TASK144_LOCAL_AVAILABILITY_FIXTURE"] {
                let name = "com.niwcyber.task141.database.\(run)"
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(name as CFString), nil, nil, true)
            }
            #endif
        }
        .background {
            if hasRetainedEditor,
               editorRestorationAttemptedPresentationID != generationController.presentationID,
               !showAddSheet, productToEdit == nil,
               Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: context.container,
                   ownerUserID: currentPendingOwnerUserID) {
                DatabaseEditorRestorationHost(presentationID: generationController.presentationID) { presentationID in
                    restoreLocalPresentation(editorPresentationID: presentationID)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: catalogSearch) { _, value in
            localPresentation?.update(presentationID: mountedPresentationID) {
                $0.barcodeFilter = value.text
                $0.exactBarcode = value.exact
            }
        }
        .onChange(of: namedEntityFilter) { _, value in
            localPresentation?.update(presentationID: mountedPresentationID) { $0.namedEntityFilter = value }
        }
        .onChange(of: selectedDatabaseSection) { _, value in
            localPresentation?.update(presentationID: mountedPresentationID) { $0.databaseSection = String(describing: value) }
        }
        .onChange(of: storefrontFilter) { _, value in
            invalidateCatalog(reset: restoringStorefrontFilter != value)
            restoringStorefrontFilter = nil
            localPresentation?.update(presentationID: mountedPresentationID) { $0.storefrontFilter = value.rawValue }
        }
        .onChange(of: productScrollAnchor) { _, value in
            localPresentation?.update(presentationID: mountedPresentationID) { $0.productScrollAnchor = value }
        }
        .task {
            presentTask140UIAnalysisIfRequested()
        }
        .task(id: storefrontFilterTaskID) {
            guard let storefrontScope else {
                storefrontAuthoringStore.activate(scope: nil)
                return
            }
            storefrontAuthoringStore.activate(scope: storefrontScope)
            storefrontAuthoringStore.resetFilter(
                storefrontFilter,
                query: barcodeFilter,
                scope: storefrontScope
            )
        }
        .onChange(of: imageScope) { previousScope, nextScope in
            guard previousScope != nextScope else { return }
            dismissProductPresentationsForImageScopeChange()
        }
        .modifier(ActivateProductImages(scope: imageScope) { images in
            images.activate(scope: imageScope)
        })
        .toolbarBackground(Color(.systemGroupedBackground), for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbar {
            // import / export + nuovo prodotto
            ToolbarItem(placement: .navigationBarTrailing) {
                let canUseToolbar = !importProgress.isRunning && !isFirstSnapshotPreparing
                let canWrite = canUseToolbar && localWriteIsAllowed()
                HStack {
                    Button {
                        // Mostra dialog per scegliere Excel vs CSV
                        showingImportOptions = true
                    } label: {
                        Label(L("database.import.title"), systemImage: "tray.and.arrow.down")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(!canWrite)
                    .accessibilityLabel(L("database.import.title"))
                    .accessibilityIdentifier("task140.database.import")

                    Button {
                        showingExportOptions = true
                    } label: {
                        Label(L("database.export.title"), systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(!canUseToolbar || !localReadIsAllowed(.priceHistory))
                    .accessibilityLabel(L("database.export.title"))

                    Button {
                        presentAddForSelectedSection()
                    } label: {
                        Label(selectedDatabaseSection.addTitle, systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(!canWrite)
                    .accessibilityLabel(selectedDatabaseSection.addTitle)
                }
            }
        }
        .background {
            if needsPresentations { databasePresentations }
        }
        .foregroundCloudWorkflowActivity(
            .importExcel,
            isActive: showingImportPicker
                || importAnalysisSession != nil
                || pendingFullImportContext != nil
                || fullImportResultPayload != nil
        )
        .foregroundCloudWorkflowActivity(.exportShare, isActive: showingExportSheet || showingExportOptions)
        .foregroundCloudWorkflowActivity(.scanner, isActive: showScanner)
        .foregroundCloudWorkflowActivity(
            .editing,
            isActive: showAddSheet
                || productToEdit != nil
                || productForHistory != nil
                || namedEntityEditor != nil
        )
        .foregroundCloudWorkflowActivity(
            .confirmationDialog,
            isActive: showingImportOptions || showingExportOptions || showingDeleteProductsConfirmation
        )
        .foregroundCloudWorkflowActivity(
            .localProgress,
            isActive: importProgress.isRunning || importProgress.showsOverlay
        )
    }

    // Si conserva lo stesso presentatore dalla prima richiesta fino
    // all'uscita dalla sezione, anche durante i callback di chiusura.
    @State private var mountedPresentations = false

    private var needsPresentations: Bool {
        mountedPresentations || showAddSheet || productToEdit != nil
            || showsUnresolvedProductDraft || productForHistory != nil
            || namedEntityEditor != nil || showingExportSheet || importAnalysisSession != nil
            || showScanner || fullImportResultPayload != nil || showingExportOptions
            || showingImportOptions || showingDeleteProductsConfirmation || showingImportPicker
            || importError != nil || importProgress.resultMessage != nil
    }

    private var databasePresentations: some View {
        Color.clear
        .onAppear { mountedPresentations = true }
        .sheet(isPresented: $showAddSheet, onDismiss: clearRetainedEditor) {
            AnyView(NavigationStack {
                EditProductView(
                    initialBarcode: pendingBarcodeForNewProduct,
                    pendingOwnerUserID: currentPendingOwnerUserID
                )
            })
        }
        .sheet(item: $productToEdit, onDismiss: clearRetainedEditor) { (product: Product) in
            AnyView(NavigationStack {
                EditProductView(
                    product: product,
                    pendingOwnerUserID: currentPendingOwnerUserID,
                    persistedConflictChangeID: persistedConflictChangeID
                )
            })
        }
        .sheet(isPresented: $showsUnresolvedProductDraft) {
            AnyView(Group {
                if let draft = unresolvedProductDraft {
                    UnresolvedProductDraftView(draft: draft) {
                        guard isCurrentModelGeneration else { return }
                        localPresentation?.update(presentationID: mountedPresentationID) { $0.editor = nil }
                        unresolvedProductDraft = nil
                    }
                }
            })
        }
        .sheet(item: $productForHistory) { (product: Product) in
            AnyView(NavigationStack {
                ProductPriceHistoryView(
                    product: product,
                    pendingOwnerUserID: currentPendingOwnerUserID
                )
            })
        }
        .sheet(item: $namedEntityEditor) { presentation in
            AnyView(NavigationStack {
                switch presentation.kind {
                case .supplier:
                    SupplierNames { names in
                        DatabaseNamedEntityEditorView(kind: .supplier, supplier: presentation.supplier, category: nil,
                            suppliers: names, categories: [], pendingOwnerUserID: currentPendingOwnerUserID)
                    }
                case .category:
                    CategoryNames { names in
                        DatabaseNamedEntityEditorView(kind: .category, supplier: nil, category: presentation.category,
                            suppliers: [], categories: names, pendingOwnerUserID: currentPendingOwnerUserID)
                    }
                }
            })
        }
        .sheet(isPresented: $showingExportSheet) {
            AnyView(Group {
                if let exportURL {
                    ShareSheet(items: [exportURL])
                } else {
                    Text(L("database.no_file_to_share"))
                        .padding()
                }
            })
        }
        .sheet(item: $importAnalysisSession, onDismiss: handleImportAnalysisDismissed) { session in
            AnyView(NavigationStack {
                ImportAnalysisView(
                    session: session,
                    hasWorkToApply: {
                        Self.hasWorkToApply(
                            session: session,
                            pendingFullImportContext: pendingFullImportContext
                        )
                    },
                    onApply: {
                        try await applyConfirmedImportAnalysis()
                    }
                )
            })
        }
        .sheet(item: $cameraScan) { scan in
            AnyView(ScannerView(
                title: L("database.scanner_title"),
                fallbackActionTitle: L("scanner.action.enter_manually"),
                onFallbackRequested: {
                    guard cameraScan?.id == scan.id else { return }
                    cameraScan = nil
                    focusSearchAfterScannerFallback()
                }
            ) { code in
                guard cameraScan?.id == scan.id else { return }
                cameraScan = nil
                catalogScan = scan
                handleDatabaseScan(code, scan: scan)
            })
        }
        .sheet(item: $onlineScan) { notice in
            CatalogPreviewView(scan: notice, valid: {
                catalogScan?.id == notice.scan.id && productToEdit == nil && !showAddSheet
                    && isCurrentModelGeneration && localReadIsAllowed(.catalog)
                    && notice.scan.scope == .init(context, owner: currentPendingOwnerUserID)
            }, create: {
                handleDatabaseScan(notice.code, scan: notice.scan, verified: true)
            })
        }
        .alert(item: $scanNotice) { notice in
            let title = Text(L("database.scanner_title"))
            let message = Text(L(notice.message))
            if notice.canCreate {
                return Alert(title: title, message: message, primaryButton: .default(Text(L("catalog.scan.create"))) {
                    handleDatabaseScan(notice.code, scan: notice.scan, confirmed: true)
                }, secondaryButton: .cancel())
            }
            return Alert(title: title, message: message, dismissButton: .default(Text(L("common.ok"))))
        }
        .sheet(item: $fullImportResultPayload) { payload in
            AnyView(FullImportResultView(
                payload: payload,
                onClose: clearPresentedFullImportResult,
                onVerify: {
                    clearPresentedFullImportResult()
                    selectedDatabaseSection = .products
                    storefrontFilter = .needsUpdate
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled())
        }

        .confirmationDialog(
            L("database.export.title"),
            isPresented: $showingExportOptions,
            titleVisibility: .visible
        ) {
            Button(L("database.export.products")) {
                exportProducts()
            }
            Button(L("database.export.full")) {
                exportFullDatabase()
            }
            Button(L("common.cancel"), role: .cancel) { }
        } message: {
            Text(L("database.export.message"))
        }

        // Dialog per scegliere il tipo di import
        .confirmationDialog(
            L("database.import.title"),
            isPresented: $showingImportOptions,
            titleVisibility: .visible
        ) {
            Button(L("database.import.excel_analysis")) {
                presentImportPicker(.excelAnalysis)
            }
            .accessibilityIdentifier("task140.database.import.excel-analysis")
            Button(L("database.import.full")) {
                presentImportPicker(.fullExcel)
            }
            .accessibilityIdentifier("task140.database.import.full")
            Button(L("database.import.csv_simple")) {
                presentImportPicker(.csv)
            }
            .accessibilityIdentifier("task140.database.import.csv")
            Button(L("common.cancel"), role: .cancel) { }
        } message: {
            Text(L("database.import.message"))
        }

        .confirmationDialog(
            L("database.delete.confirm_title"),
            isPresented: $showingDeleteProductsConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("common.delete"), role: .destructive) {
                confirmDeleteProducts()
            }
            Button(L("common.cancel"), role: .cancel) {
                productsPendingDeletion = []
            }
        } message: {
            Text(L("database.delete.confirm_message", productsPendingDeletion.count))
        }

        // Un solo fileImporter gestisce i tre flussi: SwiftUI mantiene una sola
        // presentazione modale affidabile per questo ramo della view.
        .fileImporter(
            isPresented: $showingImportPicker,
            allowedContentTypes: activeImportPickerKind.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                switch activeImportPickerKind {
                case .csv:
                    importProducts(from: url)
                case .excelAnalysis:
                    importProductsFromExcel(url: url)
                case .fullExcel:
                    importFullDatabaseFromExcel(url: url)
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }

        .alert(
            L("database.error.import_title"),
            isPresented: Binding(
                get: { importError != nil },
                set: { newValue in
                    if !newValue { importError = nil }
                }
            )
        ) {
            Button(L("common.ok"), role: .cancel) {
                importError = nil
            }
        } message: {
            Text(importError ?? "")
        }
        .alert(
            importProgress.resultTitle,
            isPresented: Binding(
                get: { importProgress.resultMessage != nil },
                set: { newValue in
                    if !newValue {
                        importProgress.clearResult()
                    }
                }
            )
        ) {
            Button(L("common.ok"), role: .cancel) {
                importProgress.clearResult()
            }
        } message: {
            Text(importProgress.resultMessage ?? "")
        }
    }

    private func presentImportPicker(_ kind: ImportPickerKind) {
        activeImportPickerKind = kind
        showingImportOptions = false

        Task { @MainActor in
            await Task.yield()
            guard activeImportPickerKind == kind else { return }
            showingImportPicker = true
        }
    }

    private func presentTask140UIAnalysisIfRequested() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment[
            "TASK140_UI_IMPORT_ANALYSIS"
        ] == "1",
        !didPresentTask140UIAnalysis else {
            return
        }
        didPresentTask140UIAnalysis = true
        let analysis = ProductImportCore.analyzeImport(
            header: ["barcode", "productName", "retailPrice"],
            dataRows: [
                [" TASK140_UI_VALID ", " UI\nProduct ", "10"],
                [
                    "1E+999999999999999999999999999999999999999999999999",
                    "Rejected",
                    "10"
                ]
            ],
            existingProductsByBarcode: [:]
        )
        importAnalysisSession = ImportAnalysisSession(analysis: analysis)
        #endif
    }

    private var importProgressOverlay: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()

                ImportProgressMaterialCard(
                    importProgress: importProgress,
                    cardWidth: importSurfaceCardWidth(for: geo),
                    onCancel: cancelFullImportPreparation
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }



    // MARK: - Azioni base

    private var isCurrentModelGeneration: Bool {
        modelGenerationIsCurrent() && (localPresentation?.isCurrent(presentationID: mountedPresentationID) ?? true)
    }

    private func restoreLocalPresentation(editorPresentationID: String? = nil) {
        guard isCurrentModelGeneration else { return }
        if let editorPresentationID {
            guard editorPresentationID == generationController.presentationID,
                  editorRestorationAttemptedPresentationID != editorPresentationID else { return }
        }
        mountedPresentationID = generationController.presentationID
        guard let values = localPresentation?.admit(
            manifest: generationController.activeManifest,
            ownerUserID: currentPendingOwnerUserID,
            presentationID: generationController.presentationID,
            localAccessPermitted: Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
        ) else { return }
        if editorPresentationID == nil {
            let values = localPresentation?.resumeCatalog(presentationID: generationController.presentationID) ?? values
            // A fully admitted root with an empty draft has no editor to attach.
            // If admission was deferred, a later retained draft can still attach.
            if values.editor == nil {
                editorRestorationAttemptedPresentationID = generationController.presentationID
            }
            savedProductReceipt = values.savedProduct
            savedProductReadback = nil
            selectedDatabaseSection = DatabaseSection.allCases.first {
                String(describing: $0) == values.databaseSection
            } ?? .products
            let filter = StorefrontListFilter(rawValue: values.storefrontFilter) ?? .all
            if storefrontFilter != filter { restoringStorefrontFilter = filter }
            restoredAnchor = values.productScrollAnchor
            setCatalogSearch(.init(text: values.barcodeFilter, exact: values.exactBarcode), restoring: true)
            namedEntityFilter = values.namedEntityFilter
            storefrontFilter = filter
            productScrollAnchor = values.productScrollAnchor
            return
        }
        // One restoration attempt per mounted generation. An ordinary user
        // dismissal must not cause its retained editor to reopen on appearance.
        editorRestorationAttemptedPresentationID = editorPresentationID
        guard let editor = values.editor else { return }
        if editor.baseline == nil {
            pendingBarcodeForNewProduct = editor.originalBarcode
            showAddSheet = true
        } else {
            do {
                let remoteID = editor.remoteID
                let barcode = editor.originalBarcode
                var request = FetchDescriptor<Product>(predicate: #Predicate {
                    (remoteID != nil && $0.remoteID == remoteID)
                        || (remoteID == nil && $0.barcode == barcode)
                })
                request.fetchLimit = 2
                let matching = try context.fetch(request)
                if matching.count == 1 {
                    productToEdit = matching[0]
                    #if DEBUG
                    Task144RootObservation.recordEditorCutover("cutover-editor-restored", "current.\(mountedPresentationID == generationController.presentationID)",
                        callsite: "DatabaseView.restoreLocalPresentation")
                    #endif
                } else {
                    unresolvedProductDraft = editor
                    showsUnresolvedProductDraft = true
                }
            } catch {
                // Preserve values only; no old-generation model and no implicit create.
                unresolvedProductDraft = editor
                showsUnresolvedProductDraft = true
            }
        }
    }

    private func routePersistedCatalogConflictReview() {
        guard isCurrentModelGeneration,
              let request = localPresentation?.catalogConflictReviewRequest(presentationID: mountedPresentationID),
              Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: context.container, ownerUserID: currentPendingOwnerUserID)
        else { return }
        if let editing = productToEdit {
            guard editing.remoteID == request.remoteID else {
                conflictNavigationMessage = L("product.resolution.navigation_busy")
                return
            }
            // Reuse this editor and its retained input; only open its saved revision review.
            persistedConflictChangeID = request.changeID
            localPresentation?.clearCatalogConflictReviewRequest(id: request.id, presentationID: mountedPresentationID)
            conflictNavigationMessage = nil
            return
        }
        guard !showAddSheet, !showsUnresolvedProductDraft, unresolvedProductDraft == nil,
              productForHistory == nil, namedEntityEditor == nil, !importProgress.isRunning, importAnalysisSession == nil else {
            conflictNavigationMessage = L("product.resolution.navigation_busy")
            return
        }
        do {
            let remoteID = request.remoteID
            var descriptor = FetchDescriptor<Product>(predicate: #Predicate { $0.remoteID == remoteID })
            descriptor.fetchLimit = 2
            let matches = try context.fetch(descriptor)
            guard matches.count == 1 else {
                conflictNavigationMessage = L("product.review.unavailable")
                return
            }
            persistedConflictChangeID = request.changeID
            productToEdit = matches[0]
            localPresentation?.clearCatalogConflictReviewRequest(id: request.id, presentationID: mountedPresentationID)
            conflictNavigationMessage = nil
        } catch {
            conflictNavigationMessage = L("product.resolution.invalidated")
        }
    }

    private func clearRetainedEditor() {
        guard isCurrentModelGeneration else { return }
        localPresentation?.update(presentationID: mountedPresentationID) { $0.editor = nil }
        persistedConflictChangeID = nil
        restoreSavedProductReceipt()
        routePersistedCatalogConflictReview()
    }

    private func restoreSavedProductReceipt() {
        guard isCurrentModelGeneration else { return }
        let receipt = localPresentation?.savedProduct(presentationID: mountedPresentationID)
        if savedProductReceipt != receipt {
            savedProductReceipt = receipt
            savedProductReadback = nil
        }
    }

    private func savedProductFeedback(for product: Product) -> String? {
        guard let receipt = savedProductReceipt, receipt.matches(generationController.activeManifest),
              receipt.matches(product, readback: savedProductReadback) else { return nil }
        return L(savedProductReadback?.isCloudConfirmed == true ? "product.save.cloud_confirmed" : "product.save.local_pending")
    }

    /// The ACK commits from a separate context. Re-read the current Save
    /// after that store commits instead of relying on the view's cached models.
    private struct SavedProductReceiptReadback: View {
        let receipt: LocalProductSaveReceipt
        let container: ModelContainer
        let refresh: () -> Void

        var body: some View {
            Color.clear.frame(width: 0, height: 0)
                .task(id: receipt) { refresh() }
                .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
                    .compactMap(Self.savedContainerID)
                    .receive(on: DispatchQueue.main)) { savedContainerID in
                    guard savedContainerID == ObjectIdentifier(container) else { return }
                    refresh()
                }
        }

        nonisolated private static func savedContainerID(_ notification: Notification) -> ObjectIdentifier? {
            (notification.object as? ModelContext).map { ObjectIdentifier($0.container) }
        }
    }

    private var currentPendingOwnerUserID: UUID? {
        supabaseAuthViewModel.localMutationOwnerUserID
    }

    private var imageScope: ProductImageScope? {
        guard supabaseAuthViewModel.isSignedIn,
              let accountID = supabaseAuthViewModel.sessionInfo?.userID,
              shopContextStore.context.accountHash == AccountBindingStore.accountHash(for: accountID),
              let selectedShop = shopContextStore.context.selectedShop else {
            return nil
        }
        let bindingStore = AccountBindingStore()
        return ProductImageOwnerStoreGate.scope(
            accountID: accountID,
            selectedShop: selectedShop,
            binding: bindingStore.currentBinding,
            hasPendingReplacement: bindingStore.hasPendingReplacementJournal
        )
    }

    private var storefrontScope: StorefrontScope? {
        resolvedStorefrontScope(auth: supabaseAuthViewModel, shopContext: shopContextStore)
    }

    private var storefrontFilterTaskID: Data {
        Data("\(storefrontScope?.cacheNamespace ?? "none").\(storefrontFilter.rawValue).\(barcodeFilter)".utf8)
    }

    private func dismissProductPresentationsForImageScopeChange() {
        deletionValidationTask?.cancel()
        deletionValidationTask = nil
        scannerFallbackFocusTask?.cancel()
        scannerFallbackFocusTask = nil
        cameraScan = nil
        catalogScan = nil
        onlineScan = nil
        scanNotice = nil
        // Image capabilities can disappear during same-scope recovery while
        // the operational local editor remains explicitly authorized.
        if !isCurrentModelGeneration
            || !Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: context.container, ownerUserID: currentPendingOwnerUserID) {
            showAddSheet = false
            productToEdit = nil
            pendingBarcodeForNewProduct = nil
        }
        productForHistory = nil
    }

    private func handleDatabaseScan(_ code: String, scan: CatalogLocalReader.Scan, confirmed: Bool = false, verified: Bool = false) {
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines)
        func current() -> Bool {
            catalogScan?.id == scan.id && isCurrentModelGeneration && !isFirstSnapshotPreparing
                && productToEdit == nil && !showAddSheet
                && !(localPresentation?.hasRetainedEditor(presentationID: generationController.presentationID)
                    ?? hasRetainedEditor)
                && scan.scope == .init(context, owner: currentPendingOwnerUserID)
                && localReadIsAllowed(.catalog)
        }
        guard !cleaned.isEmpty, current() else { return }
        setCatalogSearch(catalogSearch.scanned(cleaned))
        func notify(_ key: String, canCreate: Bool = false) {
            scanNotice = .init(scan: scan, code: cleaned, message: key, canCreate: canCreate)
        }
        switch CatalogLocalReader.lookup(cleaned, in: context, scan: scan,
                                         current: current, canWrite: { localWriteIsAllowed() }) {
        case .found(let existing):
            catalogScan = nil
            productToEdit = existing
        case .absentOffline where confirmed:
            catalogScan = nil
            pendingBarcodeForNewProduct = cleaned
            showAddSheet = true
        case .absentOffline:
            notify("catalog.scan.offline", canCreate: true)
        case .verificationRequired:
            if verified, localWriteIsAllowed(), Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: context.container, ownerUserID: scan.scope.owner) {
                catalogScan = nil
                pendingBarcodeForNewProduct = cleaned
                showAddSheet = true
            } else if verified {
                notify("catalog.scan.verify")
            } else {
                onlineScan = .init(scan: scan, code: cleaned, message: "catalog.scan.verify", canCreate: false)
            }
        case .failed:
            notify("catalog.scan.failed")
        case .superseded:
            return
        }
    }

    static func deletionTargets(at offsets: IndexSet, displayed: [Product], current: [Product]) -> [Product] {
        // Gli indici appartengono alla lista mostrata. Una pubblicazione
        // concorrente non deve mai spostare il gesto su un altro prodotto.
        var targets: [Product] = []
        for index in offsets {
            guard displayed.indices.contains(index), current.indices.contains(index),
                  displayed[index].persistentModelID == current[index].persistentModelID else { return [] }
            targets.append(current[index])
        }
        return targets
    }

    private func deleteProducts(at offsets: IndexSet, page: DisplayedPage) {
        guard isCurrentModelGeneration, page.request == pageRequest, localWriteIsAllowed() else { return }
        var current = page.rows
        for index in offsets {
            guard current.indices.contains(index),
                  let item = try? CatalogLocalReader.exact(current[index].barcode, in: context),
                  page.request.filter.includes(item) else { return }
            current[index] = item
        }
        let candidates = Self.deletionTargets(at: offsets, displayed: page.rows, current: current)
        guard !candidates.isEmpty else { return }
        let remoteIDs: [UUID] = candidates.compactMap { $0.remoteID }
        if remoteIDs.isEmpty {
            productsPendingDeletion = candidates
            showingDeleteProductsConfirmation = true
            return
        }
        guard let storefrontScope else {
            importError = L("storefront.delete.validation_unavailable")
            return
        }
        deletionValidationTask?.cancel()
        deletionValidationTask = Task {
            do {
                let allowed = try await storefrontAuthoringStore.validateOperationalDeletion(
                    scope: storefrontScope,
                    productIDs: remoteIDs
                )
                guard !Task.isCancelled, self.storefrontScope == storefrontScope else { return }
                if allowed {
                    productsPendingDeletion = candidates
                    showingDeleteProductsConfirmation = true
                } else {
                    importError = L("storefront.delete.publication_first")
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                importError = L("storefront.delete.validation_unavailable")
            }
            deletionValidationTask = nil
        }
    }

    private func confirmDeleteProducts() {
        #if DEBUG
        PilotCommitTrace.b6SourceMutationBegin(categories: ["delete"])
        #endif
        defer { productsPendingDeletion = [] }
        let deletionTargets = productsPendingDeletion.map {
            (
                id: $0.persistentModelID,
                fingerprint: LocalPendingChangeLogicalKey.productFingerprintHash($0)
            )
        }

        #if DEBUG
        // Observation only: capture outside the local mutation lease. The
        // helper compares the lease carried by that fence without reacquiring it.
        let b6Scope = PilotCommitTrace.b6ObservationEnabled
            ? currentPendingOwnerUserID.flatMap {
                try? Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: $0)
            }
            : nil
        #endif
        do {
            try Task126OwnerStoreGate.withLocalMutationFence(
                modelContainer: context.container,
                ownerUserID: currentPendingOwnerUserID
            ) { freshContext in
                #if DEBUG
                var b6Tickets: [String] = []
                var b6CommitReturned = false
                defer {
                    if !b6CommitReturned, !b6Tickets.isEmpty {
                        let b6End = PilotCommitTrace.b6Now()
                        for ticket in b6Tickets {
                            PilotCommitTrace.b6LocalEnd(ticket, returned: false, ns: b6End)
                        }
                    }
                }
                #endif
                let accumulator = LocalPendingChangeAccumulator(
                    context: freshContext,
                    ownerUserID: currentPendingOwnerUserID
                )
                for target in deletionTargets {
                    let product = try Task126OwnerStoreGate.requireLocalModel(
                        Product.self,
                        id: target.id,
                        in: freshContext
                    )
                    guard product.remoteDeletedAt == nil,
                          LocalPendingChangeLogicalKey.productFingerprintHash(product)
                            == target.fingerprint else {
                        throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
                    }
                    let pendingChange = try accumulator.recordProductChange(
                        product: product,
                        operation: .delete,
                        origin: .manualCatalogSave,
                        changedFields: ["tombstone"],
                        baselineFingerprintHash: LocalPendingChangeLogicalKey.productFingerprintHash(product)
                    )
                    try accumulator.supersedeProductPriceChanges(for: product)
                    #if DEBUG
                    if PilotCommitTrace.b6ObservationEnabled,
                       let pendingChange,
                       let ticket = PilotCommitTrace.b6LocalDeleteBegin(
                        product: product,
                        intents: [LocalPendingChangeCASToken(pendingChange)],
                        scope: b6Scope
                       ) {
                        b6Tickets.append(ticket)
                    }
                    #else
                    _ = pendingChange
                    #endif
                    freshContext.delete(product)
                }
                try freshContext.save()
                #if DEBUG
                if !b6Tickets.isEmpty {
                    let b6End = PilotCommitTrace.b6Now()
                    b6CommitReturned = true
                    for ticket in b6Tickets {
                        PilotCommitTrace.b6LocalEnd(ticket, returned: true, ns: b6End)
                    }
                }
                #endif
            }
        } catch {
            #if DEBUG
            print("Errore durante l'eliminazione.")
            #endif
        }
    }

    // MARK: - Export prodotti (XLSX di default)

    private func exportProducts() {
        guard localReadIsAllowed(.priceHistory) else { return }
        do {
            // Ora esportiamo direttamente in XLSX
            let url = try makeProductsXLSX()
            exportURL = url
            showingExportSheet = true
        } catch {
            importError = L("database.error.export", error.localizedDescription)
        }
    }

    private func exportFullDatabase() {
        guard localReadIsAllowed(.priceHistory) else { return }
        do {
            let url = try makeFullDatabaseXLSX()
            exportURL = url
            showingExportSheet = true
        } catch {
            importError = L("database.error.export", error.localizedDescription)
        }
    }
    
    // MARK: - Export XLSX (writer reale tramite xlsxwriter.swift)

    /// Genera un file XLSX con la stessa struttura del CSV attuale
    private func makeProductsXLSX() throws -> URL {
        let exportRows = try exportedProductRows()

        // Stesse colonne del CSV esistente
        let headers = [
            "barcode",
            "itemNumber",
            "productName",
            "secondProductName",
            "purchasePrice",
            "retailPrice",
            "oldPurchasePrice",
            "oldRetailPrice",
            "stockQuantity",
            "supplierName",
            "categoryName"
        ]

        // Path nel temporaryDirectory (così ShareLink funziona tranquillo)
        let tmpDir = FileManager.default.temporaryDirectory
        let filename = "products_\(Int(Date().timeIntervalSince1970)).xlsx"
        let url = tmpDir.appendingPathComponent(filename)

        // Crea il workbook puntando al path completo
        // Nota: usiamo il nome completo del file, esattamente come negli esempi di xlsxwriter.swift
        // e libxlsxwriter: Workbook(name: filePath) :contentReference[oaicite:5]{index=5}
        let workbook = xlsxwriter.Workbook(name: url.path)

        // Un solo worksheet per ora
        let worksheet = workbook.addWorksheet(name: "Products")

        // Riga 0: header
        for (columnIndex, header) in headers.enumerated() {
            worksheet.write(.string(header), [0, columnIndex])
        }

        // Righe dati: dalla riga 1 in avanti
        for (rowIndex, product) in exportRows.enumerated() {
            let row = rowIndex + 1   // 0 = header, 1..n = dati

            // 0: barcode (obbligatorio)
            worksheet.write(.string(product.barcode), [row, 0])

            // 1: itemNumber
            worksheet.write(.string(product.itemNumber), [row, 1])

            // 2: nome prodotto principale
            worksheet.write(.string(product.productName), [row, 2])

            // 3: secondo nome
            worksheet.write(.string(product.secondProductName), [row, 3])

            // 4: purchasePrice (numero, non stringa)
            if let purchase = product.purchasePrice {
                worksheet.write(.number(purchase), [row, 4])
            }

            // 5: retailPrice (numero)
            if let retail = product.retailPrice {
                worksheet.write(.number(retail), [row, 5])
            }

            // 6: oldPurchasePrice (numero)
            if let oldPurchase = product.oldPurchasePrice {
                worksheet.write(.number(oldPurchase), [row, 6])
            }

            // 7: oldRetailPrice (numero)
            if let oldRetail = product.oldRetailPrice {
                worksheet.write(.number(oldRetail), [row, 7])
            }

            // 8: stockQuantity (numero)
            if let stock = product.stockQuantity {
                worksheet.write(.number(stock), [row, 8])
            }

            // 9: supplierName
            worksheet.write(.string(product.supplierName), [row, 9])

            // 10: categoryName
            worksheet.write(.string(product.categoryName), [row, 10])
        }

        workbook.close()
        try validateExportedProductsSheet(at: url, expectedRows: exportRows)
        return url
    }

    private func makeFullDatabaseXLSX() throws -> URL {
        struct ExportedPriceHistoryRow {
            let productBarcode: String
            let timestamp: Date
            let type: String
            let newPrice: Double
            let source: String
        }

        let productDescriptor = FetchDescriptor<Product>(
            sortBy: [SortDescriptor(\Product.barcode, order: .forward)]
        )
        let supplierDescriptor = FetchDescriptor<Supplier>()
        let categoryDescriptor = FetchDescriptor<ProductCategory>()
        let priceHistoryDescriptor = FetchDescriptor<ProductPrice>()

        let products = try context.fetch(productDescriptor)
        let suppliers = try context.fetch(supplierDescriptor)
            .sorted { $0.name < $1.name }
        let categories = try context.fetch(categoryDescriptor)
            .sorted { $0.name < $1.name }
        try CatalogTextPersistenceBoundary.validateFullCatalogExport(
            products: products,
            suppliers: suppliers,
            categories: categories
        )
        let productRows = try exportedProductRows(from: products)
        let priceHistoryRows = try context.fetch(priceHistoryDescriptor)
            .compactMap { entry -> ExportedPriceHistoryRow? in
                guard let barcode = entry.product?.barcode else {
                    return nil
                }

                return ExportedPriceHistoryRow(
                    productBarcode: barcode,
                    timestamp: entry.effectiveAt,
                    type: entry.type.rawValue,
                    newPrice: entry.price,
                    source: entry.source ?? ""
                )
            }
            .sorted {
                if $0.productBarcode != $1.productBarcode {
                    return $0.productBarcode < $1.productBarcode
                }
                if $0.type != $1.type {
                    return $0.type < $1.type
                }
                return $0.timestamp < $1.timestamp
            }

        let tmpDir = FileManager.default.temporaryDirectory
        let filename = "database_full_\(Int(Date().timeIntervalSince1970)).xlsx"
        let url = tmpDir.appendingPathComponent(filename)
        let workbook = xlsxwriter.Workbook(name: url.path)

        let productsSheet = workbook.addWorksheet(name: "Products")
        let productsHeaders = [
            "barcode",
            "itemNumber",
            "productName",
            "secondProductName",
            "purchasePrice",
            "retailPrice",
            "oldPurchasePrice",
            "oldRetailPrice",
            "stockQuantity",
            "supplierName",
            "categoryName"
        ]

        for (columnIndex, header) in productsHeaders.enumerated() {
            productsSheet.write(.string(header), [0, columnIndex])
        }

        for (rowIndex, product) in productRows.enumerated() {
            let row = rowIndex + 1
            productsSheet.write(.string(product.barcode), [row, 0])
            productsSheet.write(.string(product.itemNumber), [row, 1])
            productsSheet.write(.string(product.productName), [row, 2])
            productsSheet.write(.string(product.secondProductName), [row, 3])

            if let purchase = product.purchasePrice {
                productsSheet.write(.number(purchase), [row, 4])
            }
            if let retail = product.retailPrice {
                productsSheet.write(.number(retail), [row, 5])
            }
            if let oldPurchase = product.oldPurchasePrice {
                productsSheet.write(.number(oldPurchase), [row, 6])
            }
            if let oldRetail = product.oldRetailPrice {
                productsSheet.write(.number(oldRetail), [row, 7])
            }
            if let stock = product.stockQuantity {
                productsSheet.write(.number(stock), [row, 8])
            }

            productsSheet.write(.string(product.supplierName), [row, 9])
            productsSheet.write(.string(product.categoryName), [row, 10])
        }

        let suppliersSheet = workbook.addWorksheet(name: "Suppliers")
        suppliersSheet.write(.string("name"), [0, 0])
        for (rowIndex, supplier) in suppliers.enumerated() {
            suppliersSheet.write(.string(supplier.name), [rowIndex + 1, 0])
        }

        let categoriesSheet = workbook.addWorksheet(name: "Categories")
        categoriesSheet.write(.string("name"), [0, 0])
        for (rowIndex, category) in categories.enumerated() {
            categoriesSheet.write(.string(category.name), [rowIndex + 1, 0])
        }

        let priceHistorySheet = workbook.addWorksheet(name: "PriceHistory")
        let priceHistoryHeaders = [
            "productBarcode",
            "timestamp",
            "type",
            "oldPrice",
            "newPrice",
            "source"
        ]

        for (columnIndex, header) in priceHistoryHeaders.enumerated() {
            priceHistorySheet.write(.string(header), [0, columnIndex])
        }

        let timestampFormatter = DateFormatter()
        timestampFormatter.locale = Locale(identifier: "en_US_POSIX")
        timestampFormatter.timeZone = TimeZone(identifier: "UTC")
        timestampFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var previousPriceByGroup: [String: Double] = [:]
        for (rowIndex, rowData) in priceHistoryRows.enumerated() {
            let row = rowIndex + 1
            let groupKey = "\(rowData.productBarcode)|\(rowData.type)"
            let oldPrice = previousPriceByGroup[groupKey]

            priceHistorySheet.write(.string(rowData.productBarcode), [row, 0])
            priceHistorySheet.write(
                .string(timestampFormatter.string(from: rowData.timestamp)),
                [row, 1]
            )
            priceHistorySheet.write(.string(rowData.type), [row, 2])
            if let oldPrice {
                priceHistorySheet.write(.number(oldPrice), [row, 3])
            }
            priceHistorySheet.write(.number(rowData.newPrice), [row, 4])
            priceHistorySheet.write(.string(rowData.source), [row, 5])

            previousPriceByGroup[groupKey] = rowData.newPrice
        }

        workbook.close()
        try validateExportedProductsSheet(at: url, expectedRows: productRows)
        return url
    }

    private func exportedProductRows() throws -> [ExportedProductRow] {
        let descriptor = FetchDescriptor<Product>(
            sortBy: [SortDescriptor(\Product.barcode, order: .forward)]
        )

        return try exportedProductRows(from: context.fetch(descriptor))
    }

    private func exportedProductRows(
        from products: [Product]
    ) throws -> [ExportedProductRow] {
        try products.map { product in
            try CatalogTextPersistenceBoundary.validateCanonical(product)
            let purchaseSummary = priceSummary(
                for: product,
                type: .purchase,
                fallbackCurrentPrice: product.purchasePrice
            )
            let retailSummary = priceSummary(
                for: product,
                type: .retail,
                fallbackCurrentPrice: product.retailPrice
            )

            return ExportedProductRow(
                barcode: product.barcode,
                itemNumber: product.itemNumber ?? "",
                productName: product.productName ?? "",
                secondProductName: product.secondProductName ?? "",
                purchasePrice: purchaseSummary.current,
                retailPrice: retailSummary.current,
                oldPurchasePrice: purchaseSummary.previous,
                oldRetailPrice: retailSummary.previous,
                stockQuantity: product.stockQuantity,
                supplierName: resolvedSupplierName(for: product),
                categoryName: resolvedCategoryName(for: product)
            )
        }
    }

    private func priceSummary(
        for product: Product,
        type: PriceType,
        fallbackCurrentPrice: Double?
    ) -> ExportedProductPriceSummary {
        let currentProduct = resolvedCurrentProduct(for: product) ?? product
        let history = ProductPriceContract.sortedHistory(currentProduct.priceHistory, type: type)
        let current = ProductPriceContract.currentPrice(for: currentProduct, type: type) ?? fallbackCurrentPrice
        let previous = history.dropFirst().first?.price

        return ExportedProductPriceSummary(
            current: current,
            previous: previous
        )
    }

    private func resolvedSupplierName(for product: Product) -> String {
        resolvedCurrentProduct(for: product)?.supplier?.name
            ?? product.supplier?.name
            ?? ""
    }

    private func resolvedCategoryName(for product: Product) -> String {
        resolvedCurrentProduct(for: product)?.category?.name
            ?? product.category?.name
            ?? ""
    }

    private func resolvedCurrentProduct(for product: Product) -> Product? {
        let productID = product.persistentModelID
        let descriptor = FetchDescriptor<Product>(
            predicate: #Predicate<Product> { $0.persistentModelID == productID }
        )
        return try? context.fetch(descriptor).first
    }

    private func validateExportedProductsSheet(
        at url: URL,
        expectedRows: [ExportedProductRow]
    ) throws {
        let rows = try ExcelAnalyzer.readSheetByName(at: url, sheetName: "Products")
        guard let header = rows.first else {
            throw NSError(
                domain: "ExportExcel",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: L("database.validation.products_sheet_missing")]
            )
        }

        guard let barcodeIndex = header.firstIndex(of: "barcode"),
              let supplierIndex = header.firstIndex(of: "supplierName"),
              let categoryIndex = header.firstIndex(of: "categoryName") else {
            throw NSError(
                domain: "ExportExcel",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: L("database.validation.products_columns_missing")]
            )
        }

        let actualByBarcode = Dictionary(
            uniqueKeysWithValues: rows.dropFirst().compactMap { row -> (String, (String, String))? in
                let barcode = DatabaseImportPipeline.cellValue(in: row, at: barcodeIndex)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !barcode.isEmpty else { return nil }

                return (
                    barcode,
                    (
                        DatabaseImportPipeline.cellValue(in: row, at: supplierIndex)
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                        DatabaseImportPipeline.cellValue(in: row, at: categoryIndex)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
            }
        )

        for expected in expectedRows {
            guard let actual = actualByBarcode[expected.barcode] else {
                throw NSError(
                    domain: "ExportExcel",
                    code: 22,
                    userInfo: [NSLocalizedDescriptionKey: L("database.validation.missing_exported_row", expected.barcode)]
                )
            }

            let expectedSupplier = expected.supplierName.trimmingCharacters(in: .whitespacesAndNewlines)
            let expectedCategory = expected.categoryName.trimmingCharacters(in: .whitespacesAndNewlines)

            if actual.0 != expectedSupplier || actual.1 != expectedCategory {
                throw NSError(
                    domain: "ExportExcel",
                    code: 23,
                    userInfo: [
                        NSLocalizedDescriptionKey: L("database.validation.exported_values_mismatch", expected.barcode)
                    ]
                )
            }
        }
    }

    private func escapeCSVField(_ field: String) -> String {
        if field.contains(";") || field.contains("\"") || field.contains("\n") {
            var escaped = field.replacingOccurrences(of: "\"", with: "\"\"")
            escaped = "\"\(escaped)\""
            return escaped
        } else {
            return field
        }
    }

    // MARK: - Import Excel con analisi (stile Android)

    private func importProductsFromExcel(url: URL) {
        guard !importProgress.isRunning else {
            importError = L("database.error.import_in_progress")
            return
        }

        clearAllFullImportResultState()
        importError = nil
        importAnalysisSession = nil
        pendingFullImportContext = nil
        importProgress.startPreparation(jobKind: .analysisImport)

        do {
            let tempURL = try copySecurityScopedImportFileToTemporaryLocation(from: url)
            let modelContainer = context.container
            let progressState = importProgress

            Task {
                defer { try? FileManager.default.removeItem(at: tempURL) }

                do {
                    let prepared = try await DatabaseImportPipeline.prepareProductsImport(
                        from: tempURL,
                        modelContainer: modelContainer,
                        onProgress: { snapshot in
                            await MainActor.run {
                                progressState.apply(snapshot)
                            }
                        }
                    )

                    await MainActor.run {
                        pendingFullImportContext = nil
                        importAnalysisSession = ImportAnalysisSession(
                            analysis: DatabaseImportUILocalizer.analysisResult(from: prepared.analysis)
                        )
                        progressState.awaitingConfirmation()
                    }
                } catch {
                    await MainActor.run {
                        finalizeImportPreparationFailure(error)
                    }
                }
            }
        } catch {
            finalizeImportPreparationFailure(error)
        }
    }

    private func importFullDatabaseFromExcel(url: URL) {
        guard !importProgress.isRunning else {
            importError = L("database.error.import_in_progress")
            return
        }

        clearAllFullImportResultState()
        importError = nil
        importAnalysisSession = nil
        pendingFullImportContext = nil
        fullImportPrepareTask?.cancel()
        fullImportPrepareTask = nil
        fullImportPrepareTaskID = nil
        cancelledFullImportPrepareTaskID = nil
        importProgress.startPreparation(jobKind: .fullDatabaseImport)

        do {
            let tempURL = try copySecurityScopedImportFileToTemporaryLocation(from: url)
            let modelContainer = context.container
            let progressState = importProgress
            let runID = UUID()
            let task = Task {
                defer { try? FileManager.default.removeItem(at: tempURL) }

                do {
                    let prepared = try await DatabaseImportPipeline.prepareFullDatabaseImport(
                        from: tempURL,
                        modelContainer: modelContainer,
                        onProgress: { snapshot in
                            await MainActor.run {
                                progressState.apply(snapshot)
                            }
                        }
                    )

                    handlePreparedFullImportSuccess(prepared, runID: runID)
                } catch is CancellationError {
                    handlePreparedFullImportCancellation(runID: runID)
                } catch {
                    handlePreparedFullImportFailure(error, runID: runID)
                }
            }
            fullImportPrepareTask = task
            fullImportPrepareTaskID = runID
        } catch let error as LocalizedError {
            finalizeFullImportPreparationFailure(error)
        } catch {
            finalizeFullImportPreparationFailure(error)
        }
    }

    private func handleImportAnalysisDismissed() {
        importAnalysisSession = nil
        pendingFullImportContext = nil
        if importProgress.isRunning {
            importProgress.resetRunningState()
        }
        presentDeferredFullImportResultIfNeeded()
    }

    private func finalizeImportPreparationFailure(_ error: Error) {
        pendingFullImportContext = nil
        importAnalysisSession = nil
        importProgress.resetRunningState()
        importError = DatabaseImportUILocalizer.importErrorMessage(for: error)
    }

    private func finalizeFullImportPreparationFailure(_ error: Error) {
        pendingFullImportContext = nil
        importAnalysisSession = nil
        importProgress.resetRunningState()
        fullImportResultPayload = DatabaseImportUILocalizer.fullImportErrorResult(
            message: DatabaseImportUILocalizer.importErrorMessage(for: error)
        )
    }

    private func finalizeFullImportPreparationCancellation() {
        pendingFullImportContext = nil
        importAnalysisSession = nil
        importProgress.resetRunningState()
        fullImportResultPayload = DatabaseImportUILocalizer.fullImportCancelledResult()
    }

    private func handlePreparedFullImportSuccess(
        _ prepared: PreparedImportAnalysis,
        runID: UUID
    ) {
        guard fullImportPrepareTaskID == runID else {
            if cancelledFullImportPrepareTaskID == runID {
                cancelledFullImportPrepareTaskID = nil
                finalizeFullImportPreparationCancellation()
            }
            return
        }

        fullImportPrepareTask = nil
        fullImportPrepareTaskID = nil
        let existingSupplierNames = Set(
            (try? context.fetch(FetchDescriptor<Supplier>()))?
                .compactMap { normalizedImportNamedEntityName($0.name) }
            ?? []
        )
        let existingCategoryNames = Set(
            (try? context.fetch(FetchDescriptor<ProductCategory>()))?
                .compactMap { normalizedImportNamedEntityName($0.name) }
            ?? []
        )
        pendingFullImportContext = prepared.pendingFullImportContext
        importAnalysisSession = ImportAnalysisSession(
            analysis: DatabaseImportUILocalizer.analysisResult(from: prepared.analysis),
            nonProductSummary: prepared.nonProductSummary,
            pendingSupplierNames: prepared.pendingFullImportContext?.pendingSupplierNames ?? [],
            pendingCategoryNames: prepared.pendingFullImportContext?.pendingCategoryNames ?? [],
            existingSupplierNames: existingSupplierNames,
            existingCategoryNames: existingCategoryNames
        )
        importProgress.awaitingConfirmation()
    }

    private func handlePreparedFullImportCancellation(runID: UUID) {
        let isActiveRun = fullImportPrepareTaskID == runID

        if isActiveRun {
            fullImportPrepareTask = nil
            fullImportPrepareTaskID = nil
        }
        guard isActiveRun || cancelledFullImportPrepareTaskID == runID else {
            return
        }
        cancelledFullImportPrepareTaskID = nil
        finalizeFullImportPreparationCancellation()
    }

    private func handlePreparedFullImportFailure(
        _ error: Error,
        runID: UUID
    ) {
        let isActiveRun = fullImportPrepareTaskID == runID

        if isActiveRun {
            fullImportPrepareTask = nil
            fullImportPrepareTaskID = nil
        }
        guard isActiveRun || cancelledFullImportPrepareTaskID == runID else {
            return
        }
        guard cancelledFullImportPrepareTaskID != runID else {
            cancelledFullImportPrepareTaskID = nil
            finalizeFullImportPreparationCancellation()
            return
        }
        finalizeFullImportPreparationFailure(error)
    }

    private func cancelFullImportPreparation() {
        guard importProgress.canCancelPreparation,
              let runID = fullImportPrepareTaskID else {
            return
        }

        cancelledFullImportPrepareTaskID = runID
        importProgress.beginCancellation()
        fullImportPrepareTask?.cancel()
        fullImportPrepareTask = nil
        fullImportPrepareTaskID = nil
    }

    private func clearPresentedFullImportResult() {
        fullImportResultPayload = nil
    }

    private func clearAllFullImportResultState() {
        deferredFullImportResultPayload = nil
        fullImportResultPayload = nil
    }

    private func deferFullImportResultUntilAnalysisDismiss(_ payload: FullImportResultPayload) {
        deferredFullImportResultPayload = payload
    }

    private func presentDeferredFullImportResultIfNeeded() {
        guard importAnalysisSession == nil,
              let payload = deferredFullImportResultPayload else {
            return
        }

        deferredFullImportResultPayload = nil
        fullImportResultPayload = payload
    }

    private func copySecurityScopedImportFileToTemporaryLocation(from url: URL) throws -> URL {
        guard url.startAccessingSecurityScopedResource() else {
            throw NSError(
                domain: "ImportExcel",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L("database.error.file_permission_denied")]
            )
        }
        defer { url.stopAccessingSecurityScopedResource() }

        // Rifiuta il file prima di copiarlo nella sandbox temporanea.
        try ExcelImportResourcePolicy.validateSourceFile(at: url)

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        let fileName = "\(UUID().uuidString)-\(url.lastPathComponent)"
        let tempURL = tempDirectory.appendingPathComponent(fileName)
        try ExcelImportResourcePolicy.copyValidatedSourceFile(from: url, to: tempURL)
        return tempURL
    }

    @MainActor
    private static func userMessage(for result: ImportApplyResult) -> String {
        let baseMessage: String
        if let priceHistoryError = result.priceHistoryError {
            if result.priceHistoryInserted > 0 {
                baseMessage = L(
                    "database.progress.partial_success",
                    result.productsInserted,
                    result.productsUpdated,
                    priceHistoryError,
                    result.priceHistoryInserted,
                    result.priceHistoryProcessedCount
                )
            } else {
                baseMessage = L(
                    "database.progress.price_history_total_failure",
                    result.productsInserted,
                    result.productsUpdated,
                    priceHistoryError,
                    result.priceHistoryProcessedCount
                )
            }
        } else if result.priceHistoryInserted > 0 {
            baseMessage = L(
                "database.progress.success_with_price_history",
                result.productsInserted,
                result.productsUpdated,
                result.priceHistoryInserted
            )
        } else {
            baseMessage = L(
                "database.progress.success_products_only",
                result.productsInserted,
                result.productsUpdated
            )
        }

        var suffixes: [String] = []
        if result.suppliersCreated > 0 {
            suffixes.append(L("database.progress.suppliers_created_suffix", result.suppliersCreated))
        }
        if result.categoriesCreated > 0 {
            suffixes.append(L("database.progress.categories_created_suffix", result.categoriesCreated))
        }
        if result.priceHistoryUnresolved > 0 {
            suffixes.append(L("database.progress.price_history_unresolved_suffix", result.priceHistoryUnresolved))
        }

        guard !suffixes.isEmpty else { return baseMessage }
        return ([baseMessage] + suffixes).joined(separator: " ")
    }

    @MainActor
    private func applyConfirmedImportAnalysis() async throws {
        guard !importProgress.isRunning || importAnalysisSession != nil else {
            throw NSError(
                domain: "ImportExcelApply",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: L("database.error.import_in_progress")
                ]
            )
        }

        guard let confirmedSession = importAnalysisSession else {
            throw NSError(
                domain: "ImportExcelApply",
                code: 6,
                userInfo: [
                    NSLocalizedDescriptionKey: L("inventory.home.error.unknown")
                ]
            )
        }

        let modelContainer = context.container
        let progressState = importProgress
        let confirmedPendingContext = pendingFullImportContext
        let isFullDatabaseFlow = progressState.isFullDatabaseFlow
        let payload: ImportApplyPayload

        do {
            payload = try Self.makeImportApplyPayload(
                session: confirmedSession,
                pendingFullImportContext: confirmedPendingContext,
                ownerUserID: currentPendingOwnerUserID
            )
        } catch {
            progressState.resetRunningState()
            let applyMessage = L("database.error.apply_import", error.localizedDescription)
            if isFullDatabaseFlow {
                pendingFullImportContext = nil
                deferFullImportResultUntilAnalysisDismiss(
                    DatabaseImportUILocalizer.fullImportErrorResult(message: applyMessage)
                )
                importAnalysisSession = nil
                return
            }

            throw NSError(
                domain: "ImportExcelApply",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey: applyMessage
                ]
            )
        }

        importProgress.startApplying(
            jobKind: isFullDatabaseFlow ? .fullDatabaseImport : .analysisImport
        )

        do {
            let result = try await DatabaseImportPipeline.applyImportAnalysisInBackground(
                payload,
                modelContainer: modelContainer,
                onProgress: { snapshot in
                    await progressState.apply(snapshot)
                }
            )
            let storefrontDifferenceCount = await importStorefrontDifferenceCount()
            let storefrontPayload = storefrontImportResultPayload(
                result: result,
                differenceCount: storefrontDifferenceCount
            )
            pendingFullImportContext = nil
            if isFullDatabaseFlow {
                progressState.resetRunningState()
                deferFullImportResultUntilAnalysisDismiss(
                    storefrontPayload
                )
                importAnalysisSession = nil
                return
            }

            progressState.finishSuccess(message: Self.userMessage(for: result))
            deferFullImportResultUntilAnalysisDismiss(storefrontPayload)
        } catch {
            let applyMessage = L("database.error.apply_import", error.localizedDescription)
            pendingFullImportContext = nil
            if isFullDatabaseFlow {
                progressState.resetRunningState()
                deferFullImportResultUntilAnalysisDismiss(
                    DatabaseImportUILocalizer.fullImportErrorResult(message: applyMessage)
                )
                importAnalysisSession = nil
                return
            }

            importAnalysisSession = nil
            progressState.finishError(message: applyMessage)
            throw NSError(
                domain: "ImportExcelApply",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: applyMessage
                ]
            )
        }
    }

    private func importStorefrontDifferenceCount() async -> Int? {
        guard let storefrontScope else { return nil }
        do {
            return try await storefrontAuthoringStore.needsUpdateCount(scope: storefrontScope)
        } catch {
            return nil
        }
    }

    private func storefrontImportResultPayload(
        result: ImportApplyResult,
        differenceCount: Int?
    ) -> FullImportResultPayload {
        let updated = result.productsInserted + result.productsUpdated
        let summary: String
        if let differenceCount {
            summary = L("storefront.import.summary", updated, differenceCount)
        } else {
            summary = L("storefront.import.summary_unverified", updated)
        }
        return FullImportResultPayload(
            kind: .success,
            title: L("database.progress.completed_title"),
            summary: summary,
            metrics: [],
            notes: []
        )
    }

    @MainActor
    private static func makeImportApplyPayload(
        session: ImportAnalysisSession,
        pendingFullImportContext: PendingFullImportContext?,
        ownerUserID: UUID?
    ) throws -> ImportApplyPayload {
        guard !session.errors.contains(where: \.blocksApply) else {
            throw NSError(
                domain: "ImportExcelApply",
                code: 7,
                userInfo: [
                    NSLocalizedDescriptionKey: L("catalog.text.import.apply_blocked")
                ]
            )
        }
        guard hasWorkToApply(session: session, pendingFullImportContext: pendingFullImportContext) else {
            throw NSError(
                domain: "ImportExcelApply",
                code: 5,
                userInfo: [
                    NSLocalizedDescriptionKey: L("inventory.home.error.unknown")
                ]
            )
        }
        let verifiedScope = try ownerUserID.map {
            try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: $0)
        }

        return ImportApplyPayload(
            newProducts: session.newProducts,
            updatedProducts: session.updatedProducts,
            pendingPriceHistoryEntries: pendingFullImportContext?.priceHistoryEntries ?? [],
            alreadyPresentPriceHistoryCount: pendingFullImportContext?.alreadyPresentPriceHistoryCount ?? 0,
            unresolvedPriceHistoryCount: pendingFullImportContext?.unresolvedPriceHistoryCount ?? 0,
            pendingSupplierNames: pendingFullImportContext?.pendingSupplierNames ?? [],
            pendingCategoryNames: pendingFullImportContext?.pendingCategoryNames ?? [],
            recordPriceHistory: !(pendingFullImportContext?.suppressAutomaticProductPriceHistory ?? false),
            ownerUserID: ownerUserID,
            verifiedScope: verifiedScope
        )
    }

    @MainActor
    private static func hasWorkToApply(
        session: ImportAnalysisSession,
        pendingFullImportContext: PendingFullImportContext?
    ) -> Bool {
        !session.newProducts.isEmpty
        || !session.updatedProducts.isEmpty
        || (pendingFullImportContext?.hasWorkToApply ?? false)
    }

    // MARK: - Import CSV

    private func importProducts(from url: URL) {
        do {
            guard url.startAccessingSecurityScopedResource() else {
                throw NSError(domain: "Import", code: 1, userInfo: [NSLocalizedDescriptionKey: L("database.error.file_permission_denied")])
            }
            defer { url.stopAccessingSecurityScopedResource() }

            let data = try ExcelImportResourcePolicy.readWholeDocument(at: url)
            guard let content = String(data: data, encoding: .utf8) else {
                throw NSError(domain: "Import", code: 2, userInfo: [NSLocalizedDescriptionKey: L("database.error.file_not_utf8")])
            }

            let rows = try CatalogCSVParser.parse(content)
            guard let header = rows.first else { return }
            let dataRows = rows.dropFirst().filter { row in
                row.contains { !$0.isEmpty }
            }
            var existingProductsByBarcode: [String: ProductDraft] = [:]
            let products = try context.fetch(FetchDescriptor<Product>(sortBy: [SortDescriptor(\Product.barcode)]))
            for product in products where existingProductsByBarcode[product.barcode] == nil {
                existingProductsByBarcode[product.barcode] = Self.makeDraft(product)
            }
            let analysis = ProductImportCore.analyzeImport(
                header: header,
                dataRows: Array(dataRows),
                existingProductsByBarcode: existingProductsByBarcode
            )
            pendingFullImportContext = nil
            importAnalysisSession = ImportAnalysisSession(analysis: analysis)
        } catch {
            importError = L("database.error.import", error.localizedDescription)
        }
    }

    nonisolated private static func makeDraft(_ product: Product) -> ProductDraft {
        ProductDraft(
            barcode: product.barcode,
            itemNumber: product.itemNumber,
            productName: product.productName,
            secondProductName: product.secondProductName,
            purchasePrice: product.purchasePrice,
            retailPrice: product.retailPrice,
            stockQuantity: product.stockQuantity,
            supplierName: product.supplier?.name,
            categoryName: product.category?.name
        )
    }

    nonisolated fileprivate static let createChangedFields = [
        "barcode",
        "itemNumber",
        "productName",
        "secondProductName",
        "purchasePrice",
        "retailPrice",
        "stockQuantity",
        "supplierName",
        "categoryName"
    ]

}

/// A passive lifecycle witness for the same Database presenter that owns the
/// editor sheet. It carries no model, draft, owner or admission authority.
private struct DatabaseEditorRestorationHost: UIViewControllerRepresentable {
    let presentationID: String
    let onAttached: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> Controller {
        context.coordinator.configure(presentationID: presentationID, onAttached: onAttached)
        let controller = Controller()
        controller.coordinator = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        context.coordinator.configure(presentationID: presentationID, onAttached: onAttached)
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: Coordinator) {
        controller.invalidate()
        coordinator.invalidate()
    }

    final class Coordinator {
        private var presentationID: String?
        private var onAttached: ((String) -> Void)?
        private var isInvalidated = false

        func configure(presentationID: String, onAttached: @escaping (String) -> Void) {
            guard !isInvalidated else { return }
            self.presentationID = presentationID
            self.onAttached = onAttached
        }

        func attached() {
            guard !isInvalidated, let presentationID else { return }
            onAttached?(presentationID)
        }

        func invalidate() {
            isInvalidated = true
            presentationID = nil
            onAttached = nil
        }
    }

    final class Controller: UIViewController {
        weak var coordinator: Coordinator?
        private var isVisible = false
        private var isInvalidated = false

        override func loadView() {
            let surface = UIView()
            surface.backgroundColor = .clear
            surface.isUserInteractionEnabled = false
            view = surface
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            isVisible = true
            guard !isInvalidated,
                  let window = viewIfLoaded?.window, let parent else { return }
            var ancestor: UIViewController? = parent
            while let controller = ancestor {
                guard controller.viewIfLoaded?.window === window else { return }
                ancestor = controller.parent
            }
            guard isVisible else { return }
            coordinator?.attached()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            isVisible = false
        }

        func invalidate() {
            isInvalidated = true
            isVisible = false
            coordinator = nil
        }
    }
}
