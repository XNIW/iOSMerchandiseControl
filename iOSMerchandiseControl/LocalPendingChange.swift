import Foundation
import SwiftData

nonisolated enum LocalPendingChangeEntityKind: String, CaseIterable, Sendable {
    case product
    case supplier
    case productCategory
    case productPrice
    case importBatch
    case historySession

    var isCatalogKind: Bool {
        switch self {
        case .product, .supplier, .productCategory, .importBatch:
            return true
        case .productPrice, .historySession:
            return false
        }
    }
}

nonisolated enum LocalPendingChangeOperation: String, CaseIterable, Sendable {
    case create
    case update
    case delete
    case upsert
}

nonisolated enum LocalPendingChangeStatus: String, CaseIterable, Sendable {
    case pending
    case superseded
    case blocked
    case staleBaseline
    case sent
    case acknowledged

    var isTerminal: Bool {
        self == .superseded || self == .acknowledged
    }
}

nonisolated enum LocalPendingChangeOrigin: String, CaseIterable, Sendable {
    case manualCatalogSave
    case confirmedImport
    case productPriceSave
    case historySessionSave
    case reconciliation
}

@Model
final class LocalPendingChange {
    var changeID: String
    var recordSchemaVersion: Int
    var ownerUserID: String?
    var ownerHash: String?
    var storeId: String?
    var localStoreId: String?
    var syncProtocolVersion: Int = Task126SyncPolicy.syncProtocolVersion
    var schemaVersion: Int = Task126SyncPolicy.localSchemaVersion
    var storeEpoch: Int = Task126SyncPolicy.defaultStoreEpoch
    var entityKindRaw: String
    var operationRaw: String
    var statusRaw: String
    var originRaw: String
    var logicalKey: String
    var changedFieldsRaw: String
    var baselineFingerprintHash: String?
    var intendedFingerprintHash: String?
    /// Optional for older stores. User-selected time on a proposed change to the list price.
    var priceEffectiveAt: Date?
    var baseRemoteUpdatedAt: Date?
    var baseVersion: Int?
    var baseEventId: String?
    var idempotencyKey: String = UUID().uuidString.lowercased()
    var entityRemoteIDRaw: String?
    var createdAt: Date
    var updatedAt: Date
    var lastAttemptAt: Date?
    var supersededByChangeID: String?

    init(
        changeID: UUID = UUID(),
        recordSchemaVersion: Int = 1,
        ownerUserID: UUID? = nil,
        ownerHash: String? = nil,
        storeId: String? = nil,
        localStoreId: String? = nil,
        syncProtocolVersion: Int = Task126SyncPolicy.syncProtocolVersion,
        schemaVersion: Int = Task126SyncPolicy.localSchemaVersion,
        storeEpoch: Int = Task126SyncPolicy.defaultStoreEpoch,
        baseRemoteUpdatedAt: Date? = nil,
        baseVersion: Int? = nil,
        baseEventId: String? = nil,
        idempotencyKey: String? = nil,
        entityKind: LocalPendingChangeEntityKind,
        operation: LocalPendingChangeOperation,
        status: LocalPendingChangeStatus = .pending,
        origin: LocalPendingChangeOrigin,
        logicalKey: String,
        changedFields: [String] = [],
        baselineFingerprintHash: String? = nil,
        intendedFingerprintHash: String? = nil,
        entityRemoteID: UUID? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastAttemptAt: Date? = nil,
        supersededByChangeID: UUID? = nil
    ) {
        self.changeID = changeID.uuidString.lowercased()
        self.recordSchemaVersion = recordSchemaVersion
        let ownerRaw = ownerUserID?.uuidString.lowercased()
        let normalizedStoreId = Task126OwnerStoreScope.normalizedStoreId(storeId)
        self.ownerUserID = ownerRaw
        self.ownerHash = ownerHash ?? ownerRaw.map(AccountBindingStore.redactedAccountHash(for:))
        self.storeId = normalizedStoreId
        self.localStoreId = Task126OwnerStoreScope.normalizedLocalStoreId(
            localStoreId,
            storeId: normalizedStoreId
        )
        self.syncProtocolVersion = syncProtocolVersion
        self.schemaVersion = schemaVersion
        self.storeEpoch = storeEpoch
        self.entityKindRaw = entityKind.rawValue
        self.operationRaw = operation.rawValue
        self.statusRaw = status.rawValue
        self.originRaw = origin.rawValue
        self.logicalKey = logicalKey
        self.changedFieldsRaw = Self.encodeChangedFields(changedFields)
        self.baselineFingerprintHash = baselineFingerprintHash
        self.intendedFingerprintHash = intendedFingerprintHash
        self.baseRemoteUpdatedAt = baseRemoteUpdatedAt
        self.baseVersion = baseVersion
        self.baseEventId = baseEventId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeIdempotencyKey = idempotencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let safeIdempotencyKey, !safeIdempotencyKey.isEmpty {
            self.idempotencyKey = safeIdempotencyKey
        } else {
            self.idempotencyKey = changeID.uuidString.lowercased()
        }
        self.entityRemoteIDRaw = entityRemoteID?.uuidString.lowercased()
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastAttemptAt = lastAttemptAt
        self.supersededByChangeID = supersededByChangeID?.uuidString.lowercased()
    }

    var entityKind: LocalPendingChangeEntityKind {
        get { LocalPendingChangeEntityKind(rawValue: entityKindRaw) ?? .product }
        set { entityKindRaw = newValue.rawValue }
    }

    var operation: LocalPendingChangeOperation {
        get { LocalPendingChangeOperation(rawValue: operationRaw) ?? .update }
        set { operationRaw = newValue.rawValue }
    }

    var status: LocalPendingChangeStatus {
        get { LocalPendingChangeStatus(rawValue: statusRaw) ?? .pending }
        set { statusRaw = newValue.rawValue }
    }

    var origin: LocalPendingChangeOrigin {
        get { LocalPendingChangeOrigin(rawValue: originRaw) ?? .manualCatalogSave }
        set { originRaw = newValue.rawValue }
    }

    var changedFields: [String] {
        get { Self.decodeChangedFields(changedFieldsRaw) }
        set { changedFieldsRaw = Self.encodeChangedFields(newValue) }
    }

    var entityRemoteID: UUID? {
        get {
            guard let entityRemoteIDRaw else { return nil }
            return UUID(uuidString: entityRemoteIDRaw)
        }
        set {
            entityRemoteIDRaw = newValue?.uuidString.lowercased()
        }
    }

    var ownerStoreScope: Task126OwnerStoreScope {
        Task126OwnerStoreScope(
            ownerHash: ownerHash ?? ownerUserID.map(AccountBindingStore.redactedAccountHash(for:)) ?? "anonymous",
            storeId: storeId,
            localStoreId: localStoreId,
            syncProtocolVersion: syncProtocolVersion,
            schemaVersion: schemaVersion,
            storeEpoch: storeEpoch
        )
    }

    static func encodeChangedFields(_ fields: [String]) -> String {
        fields
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.lowercased() }
            .uniquedSorted()
            .joined(separator: ",")
    }

    static func decodeChangedFields(_ rawValue: String) -> [String] {
        rawValue
            .split(separator: ",")
            .map { String($0) }
            .filter { !$0.isEmpty }
    }
}

/// Immutable optimistic-concurrency receipt for an outbound local mutation.
/// It contains only redacted identifiers and value types, so it may cross an
/// async network boundary while SwiftData models and contexts never do.
nonisolated struct LocalPendingChangeCASToken: Codable, Equatable, Sendable {
    let changeID: String
    let recordSchemaVersion: Int
    let ownerUserID: String?
    let ownerHash: String?
    let storeId: String?
    let localStoreId: String?
    let syncProtocolVersion: Int
    let schemaVersion: Int
    let storeEpoch: Int
    let entityKindRaw: String
    let operationRaw: String
    let statusRaw: String
    let originRaw: String
    let logicalKey: String
    let changedFieldsRaw: String
    let baselineFingerprintHash: String?
    let intendedFingerprintHash: String?
    let priceEffectiveAt: Date?
    let baseRemoteUpdatedAt: Date?
    let baseVersion: Int?
    let baseEventId: String?
    let idempotencyKey: String
    let entityRemoteIDRaw: String?
    let updatedAt: Date
    let lastAttemptAt: Date?
    let supersededByChangeID: String?

    init(_ change: LocalPendingChange) {
        changeID = change.changeID
        recordSchemaVersion = change.recordSchemaVersion
        ownerUserID = change.ownerUserID
        ownerHash = change.ownerHash
        storeId = change.storeId
        localStoreId = change.localStoreId
        syncProtocolVersion = change.syncProtocolVersion
        schemaVersion = change.schemaVersion
        storeEpoch = change.storeEpoch
        entityKindRaw = change.entityKindRaw
        operationRaw = change.operationRaw
        statusRaw = change.statusRaw
        originRaw = change.originRaw
        logicalKey = change.logicalKey
        changedFieldsRaw = change.changedFieldsRaw
        baselineFingerprintHash = change.baselineFingerprintHash
        intendedFingerprintHash = change.intendedFingerprintHash
        priceEffectiveAt = change.priceEffectiveAt
        baseRemoteUpdatedAt = change.baseRemoteUpdatedAt
        baseVersion = change.baseVersion
        baseEventId = change.baseEventId
        idempotencyKey = change.idempotencyKey
        entityRemoteIDRaw = change.entityRemoteIDRaw
        updatedAt = change.updatedAt
        lastAttemptAt = change.lastAttemptAt
        supersededByChangeID = change.supersededByChangeID
    }

    func matches(_ change: LocalPendingChange) -> Bool {
        self == LocalPendingChangeCASToken(change)
    }

    var eventFingerprint: String {
        LocalPendingChangeLogicalKey.privacyHash([
            changeID,
            String(recordSchemaVersion),
            ownerHash ?? "",
            storeId ?? "",
            localStoreId ?? "",
            String(syncProtocolVersion),
            String(schemaVersion),
            String(storeEpoch),
            entityKindRaw,
            operationRaw,
            statusRaw,
            originRaw,
            logicalKey,
            changedFieldsRaw,
            baselineFingerprintHash ?? "",
            intendedFingerprintHash ?? "",
            baseRemoteUpdatedAt.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "",
            baseVersion.map(String.init) ?? "",
            baseEventId ?? "",
            idempotencyKey,
            entityRemoteIDRaw ?? "",
            String(updatedAt.timeIntervalSinceReferenceDate.bitPattern),
            lastAttemptAt.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "",
            supersededByChangeID ?? ""
        ].joined(separator: "|") + (priceEffectiveAt.map {
            "|priceEffectiveAt=" + String($0.timeIntervalSinceReferenceDate.bitPattern)
        } ?? ""))
    }
}

nonisolated enum LocalPendingChangeScopeMatcher {
    static func matches(
        _ change: LocalPendingChange,
        ownerUserID: UUID,
        accountHash: String,
        storeIdentity: LocalStoreIdentity
    ) -> Bool {
        let owner = ownerUserID.uuidString.lowercased()
        guard change.ownerUserID == owner,
              change.ownerHash == accountHash,
              let rawStore = change.storeId,
              let rawLocalStore = change.localStoreId else {
            return false
        }
        let store = Task126OwnerStoreScope.normalizedStoreId(rawStore)
        let localStore = Task126OwnerStoreScope.normalizedLocalStoreId(
            rawLocalStore,
            storeId: store
        )
        return store == storeIdentity.storeId
            && localStore == storeIdentity.localStoreId
            && change.syncProtocolVersion == storeIdentity.syncProtocolVersion
            && change.schemaVersion == storeIdentity.schemaVersion
            && change.storeEpoch == storeIdentity.storeEpoch
    }
}

nonisolated struct LocalPendingChangeSnapshot: Equatable, Sendable {
    var pendingCatalogChangeCount: Int
    var pendingProductPriceChangeCount: Int
    var pendingHistorySessionChangeCount: Int
    var blockedCount: Int
    var staleBaselineCount: Int
    var sentCount: Int
    var supersededRetainedCount: Int
    var isCapped: Bool

    init(
        pendingCatalogChangeCount: Int = 0,
        pendingProductPriceChangeCount: Int = 0,
        pendingHistorySessionChangeCount: Int = 0,
        blockedCount: Int = 0,
        staleBaselineCount: Int = 0,
        sentCount: Int = 0,
        supersededRetainedCount: Int = 0,
        isCapped: Bool = false
    ) {
        self.pendingCatalogChangeCount = pendingCatalogChangeCount
        self.pendingProductPriceChangeCount = pendingProductPriceChangeCount
        self.pendingHistorySessionChangeCount = pendingHistorySessionChangeCount
        self.blockedCount = blockedCount
        self.staleBaselineCount = staleBaselineCount
        self.sentCount = sentCount
        self.supersededRetainedCount = supersededRetainedCount
        self.isCapped = isCapped
    }

    static let empty = LocalPendingChangeSnapshot(
        pendingCatalogChangeCount: 0,
        pendingProductPriceChangeCount: 0,
        pendingHistorySessionChangeCount: 0,
        blockedCount: 0,
        staleBaselineCount: 0,
        sentCount: 0,
        supersededRetainedCount: 0,
        isCapped: false
    )
}

nonisolated struct LocalPendingChangeImportBatchResult: Equatable, Sendable {
    var recordedCount: Int
    var cappedCount: Int
}

nonisolated enum LocalPendingChangeAccumulatorError: Error, Equatable, Sendable {
    case activeChangeLimitExceeded(limit: Int)
}

nonisolated struct LocalPendingChangeReconciliationRecord: Sendable {
    let entityKind: LocalPendingChangeEntityKind
    let remoteID: UUID
    let remoteDeletedAt: Date?
    let fingerprintCanonical: String

    init(
        entityKind: LocalPendingChangeEntityKind,
        remoteID: UUID,
        remoteDeletedAt: Date? = nil,
        fingerprintCanonical: String
    ) {
        self.entityKind = entityKind
        self.remoteID = remoteID
        self.remoteDeletedAt = remoteDeletedAt
        self.fingerprintCanonical = fingerprintCanonical
    }
}

nonisolated final class LocalPendingChangeAccumulator {
    static let defaultMaxActiveChanges = 1_000
    static let defaultTerminalRetentionLimit = 200
    private static let activeChangesNotification = Notification.Name("localPendingChangesDidChange")

    private let context: ModelContext
    private let ownerUserID: UUID?
    private let storeIdentity: LocalStoreIdentity
    private let now: () -> Date
    private let maxActiveChanges: Int
    private let emitsNotifications: Bool
    private var cachedActiveCount: Int?

    init(
        context: ModelContext,
        ownerUserID: UUID? = nil,
        storeIdentity: LocalStoreIdentity = .anonymous,
        now: @escaping () -> Date = Date.init,
        maxActiveChanges: Int = defaultMaxActiveChanges,
        emitsNotifications: Bool = true
    ) {
        self.context = context
        self.ownerUserID = ownerUserID
        self.storeIdentity = Self.resolveStoreIdentity(
            explicit: storeIdentity,
            ownerUserID: ownerUserID
        )
        self.now = now
        self.maxActiveChanges = max(1, maxActiveChanges)
        self.emitsNotifications = emitsNotifications
    }

    private static func resolveStoreIdentity(
        explicit: LocalStoreIdentity,
        ownerUserID: UUID?
    ) -> LocalStoreIdentity {
        guard explicit == .anonymous, let ownerUserID else {
            return explicit
        }
        guard ShopContextSelection.selectedShopID(ownerUserID: ownerUserID) != nil else {
            return .anonymous
        }
        return ShopContextSelection.localStoreIdentity(ownerUserID: ownerUserID)
    }

    @discardableResult
    func recordProductChange(
        product: Product,
        operation: LocalPendingChangeOperation,
        origin: LocalPendingChangeOrigin,
        changedFields: [String],
        baselineFingerprintHash: String? = nil,
        intendedFingerprintHash: String? = nil
    ) throws -> LocalPendingChange? {
        if operation != .delete {
            try CatalogTextPersistenceBoundary.canonicalize(product)
        }
        let key = LocalPendingChangeLogicalKey.product(
            remoteID: product.remoteID,
            barcode: product.barcode
        )
        let intendedHash = intendedFingerprintHash ?? LocalPendingChangeLogicalKey.productFingerprintHash(product)
        let change = try recordChange(
            entityKind: .product,
            operation: operation,
            origin: origin,
            logicalKey: key,
            changedFields: changedFields,
            baselineFingerprintHash: baselineFingerprintHash,
            intendedFingerprintHash: intendedHash,
            entityRemoteID: product.remoteID
        )
        if changedFields.contains("purchasePrice") || changedFields.contains("retailPrice") {
            change?.priceEffectiveAt = nil
        }
        if operation == .delete {
            // The product itself goes away in this transaction. Retain the
            // displayed revision as a local check, never as the wire value.
            change?.baseRemoteUpdatedAt = product.remoteUpdatedAt
        }
        return change
    }

    @discardableResult
    func recordSupplierChange(
        supplier: Supplier,
        operation: LocalPendingChangeOperation,
        origin: LocalPendingChangeOrigin,
        changedFields: [String] = ["name"],
        baselineFingerprintHash: String? = nil,
        intendedFingerprintHash: String? = nil
    ) throws -> LocalPendingChange? {
        if operation != .delete {
            try CatalogTextPersistenceBoundary.canonicalize(supplier)
        }
        let key = LocalPendingChangeLogicalKey.supplier(
            remoteID: supplier.remoteID,
            name: supplier.name
        )
        let intendedHash = intendedFingerprintHash ?? LocalPendingChangeLogicalKey.supplierFingerprintHash(supplier)
        return try recordChange(
            entityKind: .supplier,
            operation: operation,
            origin: origin,
            logicalKey: key,
            changedFields: changedFields,
            baselineFingerprintHash: baselineFingerprintHash,
            intendedFingerprintHash: intendedHash,
            entityRemoteID: supplier.remoteID
        )
    }

    @discardableResult
    func recordCategoryChange(
        category: ProductCategory,
        operation: LocalPendingChangeOperation,
        origin: LocalPendingChangeOrigin,
        changedFields: [String] = ["name"],
        baselineFingerprintHash: String? = nil,
        intendedFingerprintHash: String? = nil
    ) throws -> LocalPendingChange? {
        if operation != .delete {
            try CatalogTextPersistenceBoundary.canonicalize(category)
        }
        let key = LocalPendingChangeLogicalKey.category(
            remoteID: category.remoteID,
            name: category.name
        )
        let intendedHash = intendedFingerprintHash ?? LocalPendingChangeLogicalKey.categoryFingerprintHash(category)
        return try recordChange(
            entityKind: .productCategory,
            operation: operation,
            origin: origin,
            logicalKey: key,
            changedFields: changedFields,
            baselineFingerprintHash: baselineFingerprintHash,
            intendedFingerprintHash: intendedHash,
            entityRemoteID: category.remoteID
        )
    }

    @discardableResult
    func recordProductPriceChange(
        price: ProductPrice,
        origin: LocalPendingChangeOrigin
    ) throws -> LocalPendingChange? {
        guard let product = price.product else { return nil }
        let key = LocalPendingChangeLogicalKey.productPrice(
            productRemoteID: product.remoteID,
            productBarcode: product.barcode,
            type: price.type,
            effectiveAt: price.effectiveAt
        )
        return try recordChange(
            entityKind: .productPrice,
            operation: .upsert,
            origin: origin,
            logicalKey: key,
            changedFields: ["price", "effectiveAt", "type"],
            baselineFingerprintHash: nil,
            intendedFingerprintHash: LocalPendingChangeLogicalKey.productPriceFingerprintHash(price),
            entityRemoteID: price.remoteID
        )
    }

    @discardableResult
    func recordHistorySessionChange(
        entry: HistoryEntry,
        operation: LocalPendingChangeOperation,
        origin: LocalPendingChangeOrigin = .historySessionSave,
        changedFields: [String]
    ) throws -> LocalPendingChange? {
        if let ownerUserID {
            entry.assignHistoryScope(
                ownerUserID: ownerUserID,
                selectedShopID: ShopContextSelection.selectedShopID(ownerUserID: ownerUserID),
                storeIdentity: storeIdentity
            )
        }
        let remoteID = entry.ensureHistorySessionRemoteID()
        let key = LocalPendingChangeLogicalKey.historySession(
            remoteID: remoteID,
            uid: entry.uid
        )
        return try recordChange(
            entityKind: .historySession,
            operation: operation,
            origin: origin,
            logicalKey: key,
            changedFields: changedFields,
            baselineFingerprintHash: nil,
            intendedFingerprintHash: HistorySessionPayloadCodec.fingerprintHash(
                for: HistorySessionPayloadSnapshotFactory.snapshot(for: entry, ensureRemoteID: false)
            ),
            entityRemoteID: remoteID
        )
    }

    func acknowledgeHistorySessionChange(
        entry: HistoryEntry,
        previousRemoteID: UUID? = nil
    ) throws {
        let keys = Set([
            LocalPendingChangeLogicalKey.historySession(
                remoteID: entry.remoteID,
                uid: entry.uid
            ),
            previousRemoteID.map {
                LocalPendingChangeLogicalKey.historySession(
                    remoteID: $0,
                    uid: entry.uid
                )
            }
        ].compactMap { $0 })
        let timestamp = now()
        for key in keys {
            for change in try fetchChanges(entityKind: .historySession, logicalKey: key)
                where !change.status.isTerminal {
                change.status = .acknowledged
                change.updatedAt = timestamp
            }
        }
    }

    func supersedeProductPriceChanges(for product: Product) throws {
        let timestamp = now()
        var didSupersede = false
        let protected = try ManualPendingAtomicRequestStore.protectedChangeIDs(context: context)
        let keys = Set(product.priceHistory.flatMap { price in
            [
                LocalPendingChangeLogicalKey.productPrice(
                    productRemoteID: product.remoteID,
                    productBarcode: product.barcode,
                    type: price.type,
                    effectiveAt: price.effectiveAt
                ),
                LocalPendingChangeLogicalKey.productPrice(
                    productRemoteID: nil,
                    productBarcode: product.barcode,
                    type: price.type,
                    effectiveAt: price.effectiveAt
                )
            ]
        })
        let changes = try keys.flatMap { try fetchChanges(entityKind: .productPrice, logicalKey: $0) }
        guard changes.allSatisfy({ !protected.contains($0.changeID) }) else {
            throw CatalogConflictResolutionError.reconciliationRequired
        }
        for change in changes where !change.status.isTerminal {
            change.status = .superseded
            change.updatedAt = timestamp
            didSupersede = true
        }
        if didSupersede {
            cachedActiveCount = nil
        }
    }

    @discardableResult
    func recordImportBatch(
        logicalKeys: [String],
        maxLogicalKeys: Int
    ) throws -> LocalPendingChangeImportBatchResult {
        var recordedCount = 0
        let cappedKeys = logicalKeys.prefix(max(0, maxLogicalKeys))
        for logicalKey in cappedKeys {
            if try recordChange(
                entityKind: .importBatch,
                operation: .upsert,
                origin: .confirmedImport,
                logicalKey: "import:\(LocalPendingChangeLogicalKey.privacyHash(logicalKey))",
                changedFields: ["confirmedImport"],
                failClosedOnCapacity: false
            ) != nil {
                recordedCount += 1
            }
        }

        // `recordChange(... failClosedOnCapacity: false)` reports a full
        // active-change store as nil. Count those keys as capped too; otherwise
        // an already-full store could return recorded=0/capped=0 and lose the
        // durable fail-closed marker for the import.
        let cappedCount = max(0, logicalKeys.count - recordedCount)
        if cappedCount > 0 {
            _ = try recordImportCapMarker(cappedCount: cappedCount)
        }
        return LocalPendingChangeImportBatchResult(
            recordedCount: recordedCount,
            cappedCount: cappedCount
        )
    }

    func markStatus(
        change: LocalPendingChange,
        status: LocalPendingChangeStatus
    ) {
        change.status = status
        change.updatedAt = now()
    }

    func cleanupTerminalChanges(
        retainAtMost limit: Int = defaultTerminalRetentionLimit
    ) throws {
        let descriptor = FetchDescriptor<LocalPendingChange>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let receipts = try LocalCatalogConflictResolutionStore.receipts(context: context)
        let protected = Set(receipts.flatMap { Array($0.1.resolvedChangeIDs) + [$0.1.decision.successor?.changeID].compactMap { $0 } })
            .union(try ManualPendingAtomicRequestStore.protectedChangeIDs(context: context))
        let terminal = try context.fetch(descriptor).filter {
            $0.status.isTerminal && isOwnerCompatible($0) && !protected.contains($0.changeID)
        }
        for change in terminal.dropFirst(max(0, limit)) {
            context.delete(change)
        }
    }

    func reconcileAfterBaselineRefresh(
        records: [LocalPendingChangeReconciliationRecord]
    ) throws {
        let recordsByKey = Dictionary(
            uniqueKeysWithValues: records.map { record in
                (
                    LocalPendingChangeLogicalKey.remoteEntity(
                        kind: record.entityKind,
                        remoteID: record.remoteID
                    ),
                    record
                )
            }
        )
        let changes = try fetchActiveChanges()
        let protected = try ManualPendingAtomicRequestStore.protectedChangeIDs(context: context)
        let timestamp = now()

        for change in changes where !protected.contains(change.changeID) {
            guard let record = recordsByKey[change.logicalKey] else {
                continue
            }

            if record.remoteDeletedAt != nil {
                change.status = .blocked
                change.updatedAt = timestamp
                continue
            }

            let remoteHash = LocalPendingChangeLogicalKey.privacyHash(record.fingerprintCanonical)
            if let intendedHash = change.intendedFingerprintHash,
               intendedHash == remoteHash {
                change.status = .superseded
                change.updatedAt = timestamp
                continue
            }

            if let baselineHash = change.baselineFingerprintHash,
               baselineHash != remoteHash {
                change.status = .staleBaseline
                change.updatedAt = timestamp
            }
        }
    }

    private func recordChange(
        entityKind: LocalPendingChangeEntityKind,
        operation: LocalPendingChangeOperation,
        origin: LocalPendingChangeOrigin,
        logicalKey: String,
        changedFields: [String],
        status: LocalPendingChangeStatus = .pending,
        baselineFingerprintHash: String? = nil,
        intendedFingerprintHash: String? = nil,
        entityRemoteID: UUID? = nil,
        enforceCap: Bool = true,
        failClosedOnCapacity: Bool = true
    ) throws -> LocalPendingChange? {
        guard operation != .update || !changedFields.isEmpty else {
            return nil
        }

        let timestamp = now()
        let resolutions = try LocalCatalogConflictResolutionStore.receipts(context: context)
        let resolved = Set(resolutions.flatMap { $0.1.resolvedChangeIDs })
        let reservedSuccessors = Set(resolutions.compactMap { $0.1.decision.successor?.changeID })
        let existing = try fetchChanges(entityKind: entityKind, logicalKey: logicalKey)
            .filter { !$0.status.isTerminal && !resolved.contains($0.changeID) }
            .sorted { $0.updatedAt > $1.updatedAt }

        // Resolution successors already bind an exact R/base/choice. Even
        // before dispatch, a later Save receives its own distinct revision.
        let protected = try ManualPendingAtomicRequestStore.protectedChangeIDs(context: context)
        let unattempted = existing.filter {
            $0.lastAttemptAt == nil && !reservedSuccessors.contains($0.changeID) && !protected.contains($0.changeID)
        }
        if let current = unattempted.first {
            coalesce(
                current,
                operation: operation,
                origin: origin,
                changedFields: changedFields,
                baselineFingerprintHash: baselineFingerprintHash,
                intendedFingerprintHash: intendedFingerprintHash,
                entityRemoteID: entityRemoteID,
                timestamp: timestamp
            )
            for superseded in unattempted.dropFirst() {
                superseded.status = .superseded
                superseded.supersededByChangeID = current.changeID
                superseded.updatedAt = timestamp
            }
            notifyActiveChangeIfNeeded(current)
            return current.status.isTerminal ? nil : current
        }

        if enforceCap {
            guard try hasCapacityForNewActiveChange() else {
                if failClosedOnCapacity {
                    throw LocalPendingChangeAccumulatorError.activeChangeLimitExceeded(
                        limit: maxActiveChanges
                    )
                }
                return nil
            }
        }

        let change = LocalPendingChange(
            ownerUserID: ownerUserID,
            storeId: storeIdentity.storeId,
            localStoreId: storeIdentity.localStoreId,
            syncProtocolVersion: storeIdentity.syncProtocolVersion,
            schemaVersion: storeIdentity.schemaVersion,
            storeEpoch: storeIdentity.storeEpoch,
            entityKind: entityKind,
            operation: operation,
            status: status,
            origin: origin,
            logicalKey: logicalKey,
            changedFields: changedFields,
            // An attempted row/key is immutable. A later Save has its own
            // pending identity and descends from the attempted intent; only
            // that request's actual ACK can advance its remote baseline.
            baselineFingerprintHash: existing.first?.intendedFingerprintHash ?? baselineFingerprintHash,
            intendedFingerprintHash: intendedFingerprintHash,
            entityRemoteID: entityRemoteID,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        context.insert(change)
        cachedActiveCount = (cachedActiveCount ?? 0) + 1
        notifyActiveChangeIfNeeded(change)
        return change
    }

    private func notifyActiveChangeIfNeeded(_ change: LocalPendingChange) {
        guard emitsNotifications, !change.status.isTerminal else { return }
        if Thread.isMainThread {
            NotificationCenter.default.post(
                name: Self.activeChangesNotification,
                object: nil
            )
        } else {
            Task { @MainActor in
                NotificationCenter.default.post(
                    name: Self.activeChangesNotification,
                    object: nil
                )
            }
        }
    }

    private func coalesce(
        _ change: LocalPendingChange,
        operation: LocalPendingChangeOperation,
        origin: LocalPendingChangeOrigin,
        changedFields: [String],
        baselineFingerprintHash: String?,
        intendedFingerprintHash: String?,
        entityRemoteID: UUID?,
        timestamp: Date
    ) {
        let preservesFirstPendingBaseline = change.status == .pending && change.lastAttemptAt == nil
        let wasRetryableNonPending = !change.status.isTerminal && change.status != .pending
        let coalesced = PendingChangeCoalescer.coalesce(
            current: PendingChangeCoalescer.State(
                operation: change.operation,
                status: change.status,
                changedFields: change.changedFields,
                entityRemoteID: change.entityRemoteID
            ),
            incoming: operation,
            changedFields: changedFields,
            incomingEntityRemoteID: entityRemoteID
        )
        change.operation = coalesced.operation
        change.status = coalesced.status
        change.changedFields = coalesced.changedFields
        change.entityRemoteID = coalesced.entityRemoteID

        change.origin = origin
        // Coalesced local edits still descend from the first remote baseline.
        // The intervening local body is never evidence of a cloud revision.
        change.baselineFingerprintHash = preservesFirstPendingBaseline
            ? (change.baselineFingerprintHash ?? baselineFingerprintHash)
            : (baselineFingerprintHash ?? change.baselineFingerprintHash)
        change.intendedFingerprintHash = intendedFingerprintHash ?? change.intendedFingerprintHash
        change.updatedAt = timestamp
        if wasRetryableNonPending, change.status == .pending {
            change.lastAttemptAt = nil
        }
    }

    private func hasCapacityForNewActiveChange() throws -> Bool {
        let count: Int
        if let cachedActiveCount {
            count = cachedActiveCount
        } else {
            let fetched = try fetchActiveChanges()
            cachedActiveCount = fetched.count
            count = fetched.count
        }
        return count < maxActiveChanges
    }

    private func recordImportCapMarker(
        cappedCount: Int,
        timestamp: Date? = nil
    ) throws -> LocalPendingChange? {
        let key = "import:cap:\(ownerUserID?.uuidString.lowercased() ?? "unknown")"
        return try recordChange(
            entityKind: .importBatch,
            operation: .upsert,
            origin: .confirmedImport,
            logicalKey: key,
            changedFields: ["capped", "count"],
            status: .blocked,
            baselineFingerprintHash: nil,
            intendedFingerprintHash: LocalPendingChangeLogicalKey.privacyHash("capped:\(cappedCount):\(timestamp ?? now())"),
            entityRemoteID: nil,
            enforceCap: false
        )
    }

    private func fetchChanges(
        entityKind: LocalPendingChangeEntityKind,
        logicalKey: String
    ) throws -> [LocalPendingChange] {
        let rawKind = entityKind.rawValue
        let descriptor = FetchDescriptor<LocalPendingChange>(
            predicate: #Predicate<LocalPendingChange> { change in
                change.entityKindRaw == rawKind && change.logicalKey == logicalKey
            },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return try context.fetch(descriptor).filter(isOwnerCompatible)
    }

    private func fetchActiveChanges() throws -> [LocalPendingChange] {
        let descriptor = FetchDescriptor<LocalPendingChange>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let resolved = try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context)
        return try context.fetch(descriptor).filter {
            !$0.status.isTerminal && isOwnerCompatible($0) && !resolved.contains($0.changeID)
        }
    }

    private func isOwnerCompatible(_ change: LocalPendingChange) -> Bool {
        guard let ownerUserID = ownerUserID?.uuidString.lowercased() else {
            return change.ownerUserID == nil
                && change.storeId != nil
                && Task126OwnerStoreScope.normalizedStoreId(change.storeId) == storeIdentity.storeId
                && change.localStoreId != nil
                && Task126OwnerStoreScope.normalizedLocalStoreId(
                    change.localStoreId,
                    storeId: storeIdentity.storeId
                ) == storeIdentity.localStoreId
                && change.syncProtocolVersion == storeIdentity.syncProtocolVersion
                && change.schemaVersion == storeIdentity.schemaVersion
                && change.storeEpoch == storeIdentity.storeEpoch
        }
        guard change.ownerUserID == ownerUserID else {
            return false
        }
        let changeStore = Task126OwnerStoreScope.normalizedStoreId(change.storeId)
        let changeLocalStore = Task126OwnerStoreScope.normalizedLocalStoreId(
            change.localStoreId,
            storeId: changeStore
        )
        return change.storeId != nil
            && changeStore == storeIdentity.storeId
            && change.localStoreId != nil
            && changeLocalStore == storeIdentity.localStoreId
            && change.syncProtocolVersion == storeIdentity.syncProtocolVersion
            && change.schemaVersion == storeIdentity.schemaVersion
            && change.storeEpoch == storeIdentity.storeEpoch
    }
}

nonisolated final class LocalPendingChangeSnapshotProvider {
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func loadSnapshot(
        ownerUserID: UUID?,
        storeIdentity: LocalStoreIdentity? = nil
    ) throws -> LocalPendingChangeSnapshot {
        guard let ownerUserID else {
            return .empty
        }

        let owner = ownerUserID.uuidString.lowercased()
        let descriptor = FetchDescriptor<LocalPendingChange>(
            predicate: #Predicate<LocalPendingChange> { change in
                change.ownerUserID == owner
            },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        let changes = try context.fetch(descriptor).filter {
            guard let storeIdentity else { return true }
            return Task126OwnerStoreScope.normalizedStoreId($0.storeId) == storeIdentity.storeId
        }

        let resolved = try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context)
        var snapshot = LocalPendingChangeSnapshot.empty
        for change in changes {
            if resolved.contains(change.changeID) { snapshot.supersededRetainedCount += 1; continue }
            if change.status.isTerminal {
                if change.status == .superseded {
                    snapshot.supersededRetainedCount += 1
                }
                continue
            }
            if change.entityKind == .importBatch,
               change.logicalKey.hasPrefix("import:cap:") {
                snapshot.isCapped = true
            }
            switch change.status {
            case .pending:
                if change.entityKind.isCatalogKind {
                    snapshot.pendingCatalogChangeCount += 1
                } else if change.entityKind == .productPrice {
                    snapshot.pendingProductPriceChangeCount += 1
                } else if change.entityKind == .historySession {
                    snapshot.pendingHistorySessionChangeCount += 1
                }
            case .blocked:
                snapshot.blockedCount += 1
                if change.entityKind.isCatalogKind {
                    snapshot.pendingCatalogChangeCount += 1
                } else if change.entityKind == .productPrice {
                    snapshot.pendingProductPriceChangeCount += 1
                } else if change.entityKind == .historySession {
                    snapshot.pendingHistorySessionChangeCount += 1
                }
            case .staleBaseline:
                snapshot.staleBaselineCount += 1
                if change.entityKind.isCatalogKind {
                    snapshot.pendingCatalogChangeCount += 1
                } else if change.entityKind == .productPrice {
                    snapshot.pendingProductPriceChangeCount += 1
                } else if change.entityKind == .historySession {
                    snapshot.pendingHistorySessionChangeCount += 1
                }
            case .sent:
                snapshot.sentCount += 1
                if change.entityKind.isCatalogKind {
                    snapshot.pendingCatalogChangeCount += 1
                } else if change.entityKind == .productPrice {
                    snapshot.pendingProductPriceChangeCount += 1
                } else if change.entityKind == .historySession {
                    snapshot.pendingHistorySessionChangeCount += 1
                }
            case .superseded, .acknowledged:
                // Filtered before cap detection so retained terminal import
                // sentinels cannot permanently block same-scope recovery.
                continue
            }
        }
        snapshot.pendingHistorySessionChangeCount = max(
            snapshot.pendingHistorySessionChangeCount,
            try dirtyHistorySessionCount(ownerUserID: ownerUserID, storeIdentity: storeIdentity)
        )
        return snapshot
    }

    private func dirtyHistorySessionCount(ownerUserID: UUID, storeIdentity: LocalStoreIdentity?) throws -> Int {
        let descriptor = FetchDescriptor<HistoryEntry>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        return try context.fetch(descriptor).filter { entry in
            guard entry.isHistorySessionDirtyForCloud else { return false }
            guard let storeIdentity else { return true }
            return entry.isCompatibleWithHistoryScope(
                ownerUserID: ownerUserID,
                selectedShopID: UUID(uuidString: storeIdentity.storeId),
                storeIdentity: storeIdentity
            )
        }.count
    }
}

@MainActor
protocol SupabaseManualSyncLocalPendingChangeCounting: AnyObject {
    func pendingLocalChangeSnapshot(ownerUserID: UUID) async throws -> LocalPendingChangeSnapshot
}

@MainActor
final class LocalPendingChangePendingAdapter:
    SupabaseManualSyncCatalogPendingCounting,
    SupabaseManualSyncProductPricePendingCounting,
    SupabaseManualSyncLocalPendingChangeCounting
{
    private let provider: LocalPendingChangeSnapshotProvider

    init(context: ModelContext) {
        self.provider = LocalPendingChangeSnapshotProvider(context: context)
    }

    func pendingLocalChangeSnapshot(ownerUserID: UUID) async throws -> LocalPendingChangeSnapshot {
        try Task.checkCancellation()
        return try provider.loadSnapshot(ownerUserID: ownerUserID)
    }

    func pendingCatalogChangeCount(ownerUserID: UUID) async throws -> Int {
        let snapshot = try await pendingLocalChangeSnapshot(ownerUserID: ownerUserID)
        return snapshot.pendingCatalogChangeCount
    }

    func pendingProductPriceChangeCount(ownerUserID: UUID) async throws -> Int {
        let snapshot = try await pendingLocalChangeSnapshot(ownerUserID: ownerUserID)
        return snapshot.pendingProductPriceChangeCount
    }
}

nonisolated enum LocalPendingChangeLogicalKey {
    static func product(remoteID: UUID?, barcode: String) -> String {
        if let remoteID {
            return remoteEntity(kind: .product, remoteID: remoteID)
        }
        return "product:local:\(privacyHash(normalize(barcode)))"
    }

    static func supplier(remoteID: UUID?, name: String) -> String {
        if let remoteID {
            return remoteEntity(kind: .supplier, remoteID: remoteID)
        }
        return "supplier:local:\(privacyHash(normalize(name)))"
    }

    static func category(remoteID: UUID?, name: String) -> String {
        if let remoteID {
            return remoteEntity(kind: .productCategory, remoteID: remoteID)
        }
        return "category:local:\(privacyHash(normalize(name)))"
    }

    static func productPrice(
        productRemoteID: UUID?,
        productBarcode: String,
        type: PriceType,
        effectiveAt: Date
    ) -> String {
        let productPart: String
        if let productRemoteID {
            productPart = "remote:\(productRemoteID.uuidString.lowercased())"
        } else {
            productPart = "local:\(privacyHash(normalize(productBarcode)))"
        }
        let effectiveAtKey = effectiveAtMicrosecondKey(effectiveAt)
        return "price:\(privacyHash("\(productPart)|\(type.rawValue)|\(effectiveAtKey)"))"
    }

    static func historySession(remoteID: UUID?, uid: UUID) -> String {
        if let remoteID {
            return remoteEntity(kind: .historySession, remoteID: remoteID)
        }
        return "history:local:\(privacyHash(uid.uuidString.lowercased()))"
    }

    static func remoteEntity(
        kind: LocalPendingChangeEntityKind,
        remoteID: UUID
    ) -> String {
        "\(kind.rawValue):remote:\(remoteID.uuidString.lowercased())"
    }

    static func productFingerprintHash(_ product: Product) -> String {
        privacyHash(
            ManualPushFingerprintNormalizer.product(
                barcode: product.barcode,
                itemNumber: product.itemNumber,
                productName: product.productName,
                secondProductName: product.secondProductName,
                purchasePrice: product.purchasePrice,
                retailPrice: product.retailPrice,
                stockQuantity: product.stockQuantity,
                supplierRemoteID: product.supplier?.remoteID,
                categoryRemoteID: product.category?.remoteID
            ).canonicalString
        )
    }

    static func productFingerprintHash(_ draft: ProductDraft) -> String {
        privacyHash(
            ManualPushFingerprintNormalizer.product(
                barcode: draft.barcode,
                itemNumber: draft.itemNumber,
                productName: draft.productName,
                secondProductName: draft.secondProductName,
                purchasePrice: draft.purchasePrice,
                retailPrice: draft.retailPrice,
                stockQuantity: draft.stockQuantity,
                supplierRemoteID: nil,
                categoryRemoteID: nil
            ).canonicalString
        )
    }

    static func supplierFingerprintHash(_ supplier: Supplier) -> String {
        privacyHash(
            ManualPushFingerprintNormalizer.supplier(name: supplier.name).canonicalString
        )
    }

    static func categoryFingerprintHash(_ category: ProductCategory) -> String {
        privacyHash(
            ManualPushFingerprintNormalizer.category(name: category.name).canonicalString
        )
    }

    static func productPriceFingerprintHash(_ price: ProductPrice) -> String {
        privacyHash(
            [
                price.product?.remoteID?.uuidString.lowercased() ?? privacyHash(normalize(price.product?.barcode ?? "")),
                price.type.rawValue,
                effectiveAtMicrosecondKey(price.effectiveAt),
                String(price.price)
            ].joined(separator: "|")
        )
    }

    static func privacyHash(_ rawValue: String) -> String {
        // Stessi byte UTF-8 e 64 cifre minuscole delle chiavi persistite.
        ShopSyncRecoveryCanonical.sha256(rawValue)
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func effectiveAtMicrosecondKey(_ date: Date) -> String {
        String(Int64((date.timeIntervalSince1970 * 1_000_000).rounded()))
    }
}

private extension Array where Element == String {
    func uniquedSorted() -> [String] {
        Array(Set(self)).sorted()
    }
}
