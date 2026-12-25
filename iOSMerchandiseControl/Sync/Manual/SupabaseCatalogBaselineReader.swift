import Foundation
import SwiftData

nonisolated enum SupabaseCatalogBaselineReadResult: Sendable, Equatable {
    case available(SupabaseCatalogManualPushBaseline)
    case missing
    case accountMismatch
    case staleSchema
    case incomplete
}

nonisolated struct SupabaseCatalogManualPushBaseline: Sendable, Equatable {
    let runID: UUID
    let ownerUserUUID: UUID
    let appliedAt: Date?
    let baseline: ManualPushBaseline
}

nonisolated enum SupabaseCatalogBaselineDebugStatus: String, Sendable, Equatable {
    case absent
    case valid
    case stale
    case accountMismatch
    case incomplete
}

nonisolated struct SupabaseCatalogBaselineDebugSummary: Sendable, Equatable {
    let status: SupabaseCatalogBaselineDebugStatus
    let appliedAt: Date?
    let ownerUserUUID: UUID?
    let accountAbbreviation: String?
    let fingerprintSchemaVersion: Int?
    let productCount: Int?
    let supplierCount: Int?
    let categoryCount: Int?
    let tombstoneCount: Int?

    static let absent = SupabaseCatalogBaselineDebugSummary(
        status: .absent,
        appliedAt: nil,
        ownerUserUUID: nil,
        accountAbbreviation: nil,
        fingerprintSchemaVersion: nil,
        productCount: nil,
        supplierCount: nil,
        categoryCount: nil,
        tombstoneCount: nil
    )
}

nonisolated struct SupabaseCatalogBaselineReader {
    nonisolated init() {}

    func readManualPushBaseline(
        context: ModelContext,
        ownerUserUUID: UUID
    ) throws -> SupabaseCatalogBaselineReadResult {
        let runs = try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRun>())
        guard let run = latestValidRun(from: runs, ownerUserUUID: ownerUserUUID) else {
            if hasStaleRun(in: runs, ownerUserUUID: ownerUserUUID) {
                return .staleSchema
            }
            if hasIncompleteRun(in: runs, ownerUserUUID: ownerUserUUID) {
                return .incomplete
            }
            if hasOtherAccountValidRun(in: runs, ownerUserUUID: ownerUserUUID) {
                return .accountMismatch
            }
            return .missing
        }

        let runID = run.baselineRunID
        let records = try context.fetch(
            FetchDescriptor<SupabaseCatalogBaselineRecord>(
                predicate: #Predicate { $0.baselineRunID == runID }
            )
        )

        let source = productDeltaSource(for: runID)
        let deltas = runs.filter { $0.source == source }
        guard !deltas.isEmpty else {
            return .available(SupabaseCatalogManualPushBaseline(
                runID: runID, ownerUserUUID: ownerUserUUID, appliedAt: run.appliedAt,
                baseline: makeManualPushBaseline(from: records)))
        }
        guard deltas.count == 1, let delta = deltas.first,
              validProductDelta(delta, base: run) else { return .incomplete }
        let deltaID = delta.baselineRunID
        let changes = try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRecord>(
            predicate: #Predicate { $0.baselineRunID == deltaID }))
        guard delta.productCount == changes.count else { return .incomplete }
        var byID: [UUID: SupabaseCatalogBaselineRecord] = [:]
        for change in changes {
            guard byID.updateValue(change, forKey: change.remoteID) == nil else { return .incomplete }
        }
        var merged = records
        for (index, record) in records.enumerated() where record.entityType == SupabaseCatalogBaselineEntityType.product.rawValue {
            guard let change = byID.removeValue(forKey: record.remoteID) else { continue }
            guard validProduct(record, in: run), validProduct(change, in: delta),
                  change.barcodeCanonical == record.barcodeCanonical,
                  let version = change.remoteUpdatedAt, version > (record.remoteUpdatedAt ?? .distantPast) else {
                return .incomplete
            }
            merged[index] = change
        }
        guard byID.isEmpty else { return .incomplete }
        return .available(SupabaseCatalogManualPushBaseline(
            runID: runID, ownerUserUUID: ownerUserUUID, appliedAt: run.appliedAt,
            baseline: makeManualPushBaseline(from: merged)))
    }

    // One sparse set per full run. Its rows never participate in a recovery
    // checkpoint, nor can this run qualify an empty, stale or different base.
    private func productDeltaSource(for baseID: UUID) -> String {
        "productAckV1|" + baseID.uuidString.lowercased()
    }

    private func validProductDelta(_ delta: SupabaseCatalogBaselineRun, base: SupabaseCatalogBaselineRun) -> Bool {
        delta.baselineRunID != base.baselineRunID && delta.ownerUserUUID == base.ownerUserUUID
            && delta.fingerprintSchemaVersion == base.fingerprintSchemaVersion
            && delta.runKey == SupabaseCatalogBaselineRun.makeRunKey(
                ownerUserUUID: base.ownerUserUUID, baselineRunID: delta.baselineRunID)
            && delta.status == SupabaseCatalogBaselineStatus.valid.rawValue
            && delta.productCount.map { $0 > 0 && $0 <= (base.productCount ?? 0) } == true
    }

    private func validProduct(_ record: SupabaseCatalogBaselineRecord, in run: SupabaseCatalogBaselineRun) -> Bool {
        record.ownerUserUUID == run.ownerUserUUID && record.fingerprintSchemaVersion == run.fingerprintSchemaVersion
            && record.source == run.source && record.entityType == SupabaseCatalogBaselineEntityType.product.rawValue
            && record.baselineRunID == run.baselineRunID && record.remoteDeletedAt == nil
            && record.recordKey == SupabaseCatalogBaselineRecord.makeRecordKey(
                baselineRunID: run.baselineRunID, entityType: .product, remoteID: record.remoteID)
    }

    /// The caller holds the current scope writer lease and commits this with
    /// the exact pending ACK. A new full pull always supersedes the whole set.
    func stageProductAcknowledgement(_ row: RemoteInventoryProductRow, owner: UUID, shop: UUID,
                                     context: ModelContext) throws -> Bool {
        guard row.ownerUserID == owner, row.shopID == shop, row.deletedAt == nil,
              let version = SupabaseRemoteDateParser.parse(row.updatedAt) else { return false }
        let runs = try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRun>())
        guard let base = latestValidRun(from: runs, ownerUserUUID: owner),
              let count = base.productCount, count > 0 else { return false }
        func find(_ run: SupabaseCatalogBaselineRun) throws -> SupabaseCatalogBaselineRecord? {
            let key = SupabaseCatalogBaselineRecord.makeRecordKey(
                baselineRunID: run.baselineRunID, entityType: .product, remoteID: row.id)
            return try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRecord>(
                predicate: #Predicate { $0.recordKey == key })).first
        }
        guard let original = try find(base), original.remoteID == row.id, validProduct(original, in: base),
              original.barcodeCanonical == ManualPushFingerprintNormalizer.semanticString(row.barcode),
              version > (original.remoteUpdatedAt ?? .distantPast) else { return false }
        let source = productDeltaSource(for: base.baselineRunID)
        let existing = runs.filter { $0.source == source }
        guard existing.count <= 1 else { return false }
        let now = Date()
        let delta: SupabaseCatalogBaselineRun
        let previous: SupabaseCatalogBaselineRecord?
        if let current = existing.first {
            guard validProductDelta(current, base: base) else { return false }
            delta = current
            previous = try find(current)
        } else {
            delta = SupabaseCatalogBaselineRun(ownerUserUUID: owner, status: .valid, productCount: 0)
            delta.source = source
            previous = nil
        }
        let fingerprint = ManualPushFingerprintNormalizer.product(
            barcode: row.barcode, itemNumber: row.itemNumber, productName: row.productName,
            secondProductName: row.secondProductName, purchasePrice: row.purchasePrice, retailPrice: row.retailPrice,
            stockQuantity: row.stockQuantity, supplierRemoteID: row.supplierID, categoryRemoteID: row.categoryID
        ).canonicalString
        if let previous {
            guard validProduct(previous, in: delta), previous.remoteID == row.id,
                  previous.barcodeCanonical == original.barcodeCanonical,
                  let prior = previous.remoteUpdatedAt, version >= prior else { return false }
            if version == prior { return previous.fingerprintCanonical == fingerprint }
            previous.remoteUpdatedAt = version
            previous.fingerprintCanonical = fingerprint
            previous.updatedAt = now
        } else {
            guard let total = delta.productCount, total < count else { return false }
            let record = SupabaseCatalogBaselineRecord(
                baselineRunID: delta.baselineRunID, ownerUserUUID: owner, entityType: .product,
                remoteID: row.id, remoteUpdatedAt: version, fingerprintCanonical: fingerprint,
                barcodeCanonical: original.barcodeCanonical)
            record.source = source
            if existing.isEmpty { context.insert(delta) }
            context.insert(record)
            delta.productCount = total + 1
        }
        delta.updatedAt = now
        delta.appliedAt = now
        return true
    }

    func debugSummary(
        context: ModelContext,
        currentUserUUID: UUID?
    ) throws -> SupabaseCatalogBaselineDebugSummary {
        let runs = try context.fetch(FetchDescriptor<SupabaseCatalogBaselineRun>())
        if let currentUserUUID,
           let run = latestValidRun(from: runs, ownerUserUUID: currentUserUUID) {
            return summary(status: .valid, run: run)
        }

        if let currentUserUUID,
           let staleRun = latestRun(
                from: runs.filter {
                    $0.ownerUserUUID == currentUserUUID
                        && isStaleRun($0)
                }
           ) {
            return summary(status: .stale, run: staleRun)
        }

        if let currentUserUUID,
           let incompleteRun = latestRun(
                from: runs.filter {
                    $0.ownerUserUUID == currentUserUUID
                        && $0.source == SupabaseCatalogBaselineSource.fullPullApply.rawValue
                        && ($0.status == SupabaseCatalogBaselineStatus.building.rawValue
                            || $0.status == SupabaseCatalogBaselineStatus.partialRejected.rawValue)
                }
           ) {
            return summary(status: .incomplete, run: incompleteRun)
        }

        if let otherValid = latestRun(
            from: runs.filter {
                $0.source == SupabaseCatalogBaselineSource.fullPullApply.rawValue
                    && $0.status == SupabaseCatalogBaselineStatus.valid.rawValue
                    && $0.fingerprintSchemaVersion == SupabaseCatalogFingerprintSchema.currentVersion
                    && (currentUserUUID == nil || $0.ownerUserUUID != currentUserUUID)
            }
        ) {
            return summary(status: .accountMismatch, run: otherValid)
        }

        return .absent
    }

    private func makeManualPushBaseline(from records: [SupabaseCatalogBaselineRecord]) -> ManualPushBaseline {
        var supplierFingerprintsByRemoteID: [UUID: ManualPushFingerprint] = [:]
        var categoryFingerprintsByRemoteID: [UUID: ManualPushFingerprint] = [:]
        var productFingerprintsByRemoteID: [UUID: ManualPushFingerprint] = [:]
        var supplierIDsByNameAccumulator: [String: Set<UUID>] = [:]
        var categoryIDsByNameAccumulator: [String: Set<UUID>] = [:]
        var productIDsByBarcodeAccumulator: [String: Set<UUID>] = [:]
        var remoteProductIDsByBarcode: [String: UUID] = [:]
        var remoteSupplierIDsByName: [String: UUID] = [:]
        var remoteCategoryIDsByName: [String: UUID] = [:]
        var remoteSupplierAmbiguousNames: Set<String> = []
        var remoteCategoryAmbiguousNames: Set<String> = []
        var remoteProductAmbiguousBarcodes: Set<String> = []
        var remoteUpdatedAtBySupplierID: [UUID: Date] = [:]
        var remoteUpdatedAtByCategoryID: [UUID: Date] = [:]
        var remoteUpdatedAtByProductID: [UUID: Date] = [:]
        var remoteDeletedAtBySupplierID: [UUID: Date] = [:]
        var remoteDeletedAtByCategoryID: [UUID: Date] = [:]
        var remoteDeletedAtByProductID: [UUID: Date] = [:]

        for record in records {
            switch record.entityType {
            case SupabaseCatalogBaselineEntityType.supplier.rawValue:
                supplierFingerprintsByRemoteID[record.remoteID] = ManualPushFingerprint(
                    entityKind: .supplier,
                    version: record.fingerprintSchemaVersion,
                    canonicalString: record.fingerprintCanonical
                )
                if let lookupName = record.lookupNameCanonical {
                    supplierIDsByNameAccumulator[lookupName, default: []].insert(record.remoteID)
                }
                if let remoteUpdatedAt = record.remoteUpdatedAt {
                    remoteUpdatedAtBySupplierID[record.remoteID] = remoteUpdatedAt
                }
                if let remoteDeletedAt = record.remoteDeletedAt {
                    remoteDeletedAtBySupplierID[record.remoteID] = remoteDeletedAt
                }
            case SupabaseCatalogBaselineEntityType.productCategory.rawValue:
                categoryFingerprintsByRemoteID[record.remoteID] = ManualPushFingerprint(
                    entityKind: .productCategory,
                    version: record.fingerprintSchemaVersion,
                    canonicalString: record.fingerprintCanonical
                )
                if let lookupName = record.lookupNameCanonical {
                    categoryIDsByNameAccumulator[lookupName, default: []].insert(record.remoteID)
                }
                if let remoteUpdatedAt = record.remoteUpdatedAt {
                    remoteUpdatedAtByCategoryID[record.remoteID] = remoteUpdatedAt
                }
                if let remoteDeletedAt = record.remoteDeletedAt {
                    remoteDeletedAtByCategoryID[record.remoteID] = remoteDeletedAt
                }
            case SupabaseCatalogBaselineEntityType.product.rawValue:
            productFingerprintsByRemoteID[record.remoteID] = ManualPushFingerprint(
                entityKind: .product,
                version: record.fingerprintSchemaVersion,
                canonicalString: record.fingerprintCanonical
            )
            if let barcode = record.barcodeCanonical {
                    productIDsByBarcodeAccumulator[barcode, default: []].insert(record.remoteID)
            }
            if let remoteUpdatedAt = record.remoteUpdatedAt {
                remoteUpdatedAtByProductID[record.remoteID] = remoteUpdatedAt
            }
            if let remoteDeletedAt = record.remoteDeletedAt {
                remoteDeletedAtByProductID[record.remoteID] = remoteDeletedAt
            }
            default:
                continue
            }
        }

        for (name, remoteIDs) in supplierIDsByNameAccumulator {
            if remoteIDs.count == 1, let remoteID = remoteIDs.first {
                remoteSupplierIDsByName[name] = remoteID
            } else {
                remoteSupplierAmbiguousNames.insert(name)
            }
        }

        for (name, remoteIDs) in categoryIDsByNameAccumulator {
            if remoteIDs.count == 1, let remoteID = remoteIDs.first {
                remoteCategoryIDsByName[name] = remoteID
            } else {
                remoteCategoryAmbiguousNames.insert(name)
            }
        }

        for (barcode, remoteIDs) in productIDsByBarcodeAccumulator {
            if remoteIDs.count == 1, let remoteID = remoteIDs.first {
                remoteProductIDsByBarcode[barcode] = remoteID
            } else {
                remoteProductAmbiguousBarcodes.insert(barcode)
            }
        }

        return ManualPushBaseline(
            supplierFingerprintsByRemoteID: supplierFingerprintsByRemoteID,
            categoryFingerprintsByRemoteID: categoryFingerprintsByRemoteID,
            productFingerprintsByRemoteID: productFingerprintsByRemoteID,
            remoteSupplierIDsByName: remoteSupplierIDsByName,
            remoteCategoryIDsByName: remoteCategoryIDsByName,
            remoteProductIDsByBarcode: remoteProductIDsByBarcode,
            remoteSupplierAmbiguousNames: remoteSupplierAmbiguousNames,
            remoteCategoryAmbiguousNames: remoteCategoryAmbiguousNames,
            remoteProductAmbiguousBarcodes: remoteProductAmbiguousBarcodes,
            remoteUpdatedAtBySupplierID: remoteUpdatedAtBySupplierID,
            remoteUpdatedAtByCategoryID: remoteUpdatedAtByCategoryID,
            remoteUpdatedAtByProductID: remoteUpdatedAtByProductID,
            remoteDeletedAtBySupplierID: remoteDeletedAtBySupplierID,
            remoteDeletedAtByCategoryID: remoteDeletedAtByCategoryID,
            remoteDeletedAtByProductID: remoteDeletedAtByProductID
        )
    }

    private func latestValidRun(
        from runs: [SupabaseCatalogBaselineRun],
        ownerUserUUID: UUID
    ) -> SupabaseCatalogBaselineRun? {
        latestRun(
            from: runs.filter {
                $0.ownerUserUUID == ownerUserUUID
                    && $0.status == SupabaseCatalogBaselineStatus.valid.rawValue
                    && $0.source == SupabaseCatalogBaselineSource.fullPullApply.rawValue
                    && $0.fingerprintSchemaVersion == SupabaseCatalogFingerprintSchema.currentVersion
            }
        )
    }

    private func latestRun(from runs: [SupabaseCatalogBaselineRun]) -> SupabaseCatalogBaselineRun? {
        runs.max { lhs, rhs in
            let lhsDate = lhs.appliedAt ?? lhs.createdAt
            let rhsDate = rhs.appliedAt ?? rhs.createdAt
            if lhsDate == rhsDate {
                return lhs.baselineRunID.uuidString < rhs.baselineRunID.uuidString
            }
            return lhsDate < rhsDate
        }
    }

    private func hasStaleRun(in runs: [SupabaseCatalogBaselineRun], ownerUserUUID: UUID) -> Bool {
        runs.contains {
            $0.ownerUserUUID == ownerUserUUID
                && isStaleRun($0)
        }
    }

    private func isStaleRun(_ run: SupabaseCatalogBaselineRun) -> Bool {
        guard run.source == SupabaseCatalogBaselineSource.fullPullApply.rawValue else {
            return false
        }
        if run.status == SupabaseCatalogBaselineStatus.stale.rawValue {
            return true
        }
        return run.status == SupabaseCatalogBaselineStatus.valid.rawValue
            && run.fingerprintSchemaVersion != SupabaseCatalogFingerprintSchema.currentVersion
    }

    private func hasIncompleteRun(in runs: [SupabaseCatalogBaselineRun], ownerUserUUID: UUID) -> Bool {
        runs.contains {
            $0.ownerUserUUID == ownerUserUUID
                && $0.source == SupabaseCatalogBaselineSource.fullPullApply.rawValue
                && ($0.status == SupabaseCatalogBaselineStatus.building.rawValue
                    || $0.status == SupabaseCatalogBaselineStatus.partialRejected.rawValue)
        }
    }

    private func hasOtherAccountValidRun(in runs: [SupabaseCatalogBaselineRun], ownerUserUUID: UUID) -> Bool {
        runs.contains {
            $0.ownerUserUUID != ownerUserUUID
                && $0.source == SupabaseCatalogBaselineSource.fullPullApply.rawValue
                && $0.status == SupabaseCatalogBaselineStatus.valid.rawValue
                && $0.fingerprintSchemaVersion == SupabaseCatalogFingerprintSchema.currentVersion
        }
    }

    private func summary(
        status: SupabaseCatalogBaselineDebugStatus,
        run: SupabaseCatalogBaselineRun
    ) -> SupabaseCatalogBaselineDebugSummary {
        SupabaseCatalogBaselineDebugSummary(
            status: status,
            appliedAt: run.appliedAt,
            ownerUserUUID: run.ownerUserUUID,
            accountAbbreviation: abbreviate(run.ownerUserUUID),
            fingerprintSchemaVersion: run.fingerprintSchemaVersion,
            productCount: run.productCount,
            supplierCount: run.supplierCount,
            categoryCount: run.categoryCount,
            tombstoneCount: run.tombstoneCount
        )
    }

    private func abbreviate(_ uuid: UUID) -> String {
        String(uuid.uuidString.prefix(8)).lowercased() + "..."
    }
}
