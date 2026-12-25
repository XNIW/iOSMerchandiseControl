import CryptoKit
import Foundation
import SwiftData

final class CatalogPushService: SyncCatalogPushProviding {
    private let modelContainer: ModelContainer
    private let remote: (any SyncAutomaticCatalogRemoteWriting)?
    private let defaults: UserDefaults

    init(
        modelContainer: ModelContainer,
        remote: (any SyncAutomaticCatalogRemoteWriting)? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.modelContainer = modelContainer
        self.remote = remote
        self.defaults = defaults
    }

    func pushPendingCatalog(ownerUserID: UUID) async throws -> SyncCatalogPushResult {
        let modelContainer = self.modelContainer
        let remote = self.remote
        let defaults = self.defaults
        return try await Task.detached(priority: .utility) {
            let scope = try Task126OwnerStoreGate.captureAutomaticScope(
                ownerUserID: ownerUserID,
                defaults: defaults,
                allowsPendingSameScopeRecovery: true
            )
            let preparation = try Self.withFreshScopedContext(
                modelContainer: modelContainer,
                scope: scope,
                defaults: defaults
            ) { context -> (plan: SyncCatalogPushPlan, changeIDs: [String], isolatedRelations: IsolatedCatalogRelations) in
                let repair = try CatalogTextPendingRepair.repair(
                    context: context,
                    ownerUserID: ownerUserID,
                    storeIdentity: scope.storeIdentity,
                    isolatingInvalidTextForAutomaticPush: true,
                    save: Task126OwnerStoreGate.saveTrackedLocalChangesWithLeaseHeld,
                    validateBeforeMutation: { changes in
                        // Seal errors remain global and precede all isolation/mutation.
                        for change in changes {
                            _ = try LocalPendingBusinessAttemptStore.load(StoredCatalogMutation.self,
                                change: change, kind: "catalog", context: context, scope: scope)
                        }
                    }
                )
                let snapshot = try LocalPendingChangeSnapshotProvider(context: context)
                    .loadSnapshot(ownerUserID: ownerUserID, storeIdentity: scope.storeIdentity)
                let manualRequests = try ManualPendingAtomicRequestStore.blockingChangeIDs(context: context, scope: scope)
                var blockers: [String] = manualRequests.isEmpty ? [] : ["unconfirmedManualAtomicRequest"]
                blockers += repair.rejectedChanges.map { changeID, error in
                    Self.invalidTextDiagnostic(changeID: changeID, error: error)
                }
                if snapshot.blockedCount > 0 { blockers.append("blockedLocalChanges") }
                if snapshot.staleBaselineCount > 0 { blockers.append("staleBaselineLocalChanges") }
                if snapshot.sentCount > 0 { blockers.append("sentChangesWaitingForRetry") }
                if snapshot.isCapped { blockers.append("cappedPendingStore") }
                if remote == nil, snapshot.pendingCatalogChangeCount > 0 {
                    blockers.append("missingRemote")
                }
                let plan = SyncCatalogPushPlan(
                    ownerUserID: ownerUserID,
                    pendingChangeCount: snapshot.pendingCatalogChangeCount,
                    idempotencyKey: "catalog:\(ownerUserID.uuidString.lowercased()):\(scope.shopID.uuidString.lowercased()):\(snapshot.pendingCatalogChangeCount)",
                    blockers: SyncStringCollectionHelpers.uniquedSorted(blockers)
                )
                let changeIDs = try Self.pendingCatalogChanges(
                    context: context,
                    ownerUserID: ownerUserID,
                    scope: scope
                ).filter { repair.rejectedChanges[$0.changeID] == nil }.map(\.changeID)
                let isolatedRelations = try Self.unresolvedRejectedRelations(
                    changeIDs: Set(repair.rejectedChanges.keys), context: context)
                return (plan, changeIDs, isolatedRelations)
            }
            var result = SyncCatalogPushResult(plan: preparation.plan)
            var isolatedRelations = preparation.isolatedRelations
            guard preparation.plan.hasWork,
                  let remote else {
                return result
            }

            for changeID in preparation.changeIDs {
                let prepared: PreparedCatalogMutation?
                do {
                    let reader = remote as? any SyncVersionedCatalogRemote
                    func prepare(_ observed: ObservedProduct? = nil) throws -> PreparedCatalogMutation? {
                        try Self.withFreshScopedContext(modelContainer: modelContainer, scope: scope,
                            defaults: defaults) { context in
                            try Self.prepareMutation(changeID: changeID, context: context,
                                ownerUserID: ownerUserID, scope: scope, isolatedRelations: isolatedRelations,
                                checksVersion: reader != nil, usesReceipts: remote is any ReceiptedCatalogRemote,
                                observed: observed)
                        }
                    }
                    do {
                        prepared = try prepare()
                    } catch let lookup as ProductVersionLookup {
                        // Never suspend inside the store lease. Re-enter preparation
                        // with the exact pending token, including any intervening edit.
                        guard let reader else { throw CatalogPushError.responseMismatch }
                        let rows = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                            try await reader.fetchCatalogByIDs(supplierIDs: [], categoryIDs: [], productIDs: [lookup.id])
                        }
                        if rows.products.isEmpty {
                            // A missing or unreadable row is not proof of deletion.
                            // Preserve this edit and let unrelated records progress.
                            result.plan?.blockers.append("catalogProductUnavailable:\(changeID)")
                            continue
                        }
                        guard rows.products.count == 1, let row = rows.products.first,
                              row.id == lookup.id, row.shopID == scope.shopID, row.ownerUserID == scope.ownerUserID,
                              SyncCatalogConditionalVersion.isValidTimestamp(row.updatedAt) else {
                            throw CatalogPushError.responseMismatch
                        }
                        prepared = try prepare(ObservedProduct(pending: lookup.pending, row: row))
                    }
                } catch let error as CatalogTextValidationError {
                    // Fresh local edits can invalidate one target after preflight.
                    result.plan?.blockers.append(Self.invalidTextDiagnostic(changeID: changeID, error: error))
                    let newlyRejected = try Self.withFreshScopedContext(
                        modelContainer: modelContainer, scope: scope, defaults: defaults) { context in
                        try Self.unresolvedRejectedRelations(changeIDs: [changeID], context: context)
                    }
                    isolatedRelations.supplierIDs.formUnion(newlyRejected.supplierIDs)
                    isolatedRelations.categoryIDs.formUnion(newlyRejected.categoryIDs)
                    continue
                } catch CatalogPushError.unresolvedReference(let field) {
                    result.plan?.blockers.append("unresolvedCatalogReference:\(changeID):\(field)")
                    continue
                } catch CatalogPushError.rejectedRequiresReview {
                    result.plan?.blockers.append("catalogConflictRequiresReview:\(changeID)")
                    continue
                } catch CatalogPushError.priorUnsealedOutcomeUnconfirmed {
                    result.plan?.blockers.append("unconfirmedCatalogHistory:\(changeID)")
                    continue
                }
                guard let mutation = prepared else { continue }

                switch mutation.action {
                case .requiresReview:
                    result.plan?.blockers.append("catalogConflictRequiresReview:\(changeID)")
                    continue
                case .acknowledgeLocalOnly:
                    try Self.withFreshScopedContext(
                        modelContainer: modelContainer,
                        scope: scope,
                        defaults: defaults
                    ) { context in
                        guard let change = try Self.fetchPendingChange(
                            changeID: mutation.pending.changeID,
                            context: context
                        ), mutation.pending.matches(change),
                              LocalPendingChangeScopeMatcher.matches(
                                change,
                                ownerUserID: ownerUserID,
                                accountHash: scope.accountHash,
                                storeIdentity: scope.storeIdentity
                              ) else { return }
                        change.status = .acknowledged
                        change.updatedAt = Date()
                        try Task126OwnerStoreGate.saveTrackedLocalChangesWithLeaseHeld(context)
                    }
                case .remote(let call):
                    let dispatch: LocalPendingBusinessAttemptStore.CatalogDispatchWitness
                    do {
                        dispatch = try Self.withFreshScopedContext(modelContainer: modelContainer, scope: scope, defaults: defaults) {
                            try LocalPendingBusinessAttemptStore.beginCatalogDispatch(pending: mutation.pending, context: $0, scope: scope)
                        }
                    } catch is LocalPendingBusinessAttemptStore.ReplayRequiresReconciliation {
                        result.plan?.blockers.append("unconfirmedCatalogHistory:\(changeID)")
                        continue
                    }
                    let readBack: CatalogReadBack
                    do {
                        readBack = try await Self.execute(call, remote: remote, scope: scope, defaults: defaults)
                    } catch let rejection as SyncCatalogWriteRejectedWithoutCommit {
                        let proven = try Self.withFreshScopedContext(modelContainer: modelContainer, scope: scope, defaults: defaults) {
                            try LocalPendingBusinessAttemptStore.recordRejectedWithoutCommit(rejection,
                                pending: mutation.pending, dispatch: dispatch, context: $0, scope: scope)
                        }
                        result.plan?.blockers.append(proven ? "catalogConflictRequiresReview:\(changeID)"
                            : "unconfirmedCatalogHistory:\(changeID)")
                        continue
                    } catch CatalogPushError.conditionalWriteUnconfirmed {
                        // This seal can no longer match. The earlier outcome is
                        // still unknown and unrelated work must be able to proceed.
                        try Self.withFreshScopedContext(modelContainer: modelContainer, scope: scope, defaults: defaults) {
                            try LocalPendingBusinessAttemptStore.recordUnconfirmed(pending: mutation.pending,
                                context: $0, scope: scope, requiresReconciliation: true)
                        }
                        throw CatalogPushError.conditionalWriteUnconfirmed
                    } catch {
                        try Self.withFreshScopedContext(modelContainer: modelContainer, scope: scope, defaults: defaults) {
                            try LocalPendingBusinessAttemptStore.recordUnconfirmed(pending: mutation.pending, context: $0, scope: scope)
                        }
                        throw error
                    }
                    let outcome = try Self.withFreshScopedContext(
                        modelContainer: modelContainer,
                        scope: scope,
                        defaults: defaults
                    ) { context in
                        try Self.applyReadBack(
                            readBack,
                            mutation: mutation,
                            context: context,
                            ownerUserID: ownerUserID,
                            plan: preparation.plan,
                            singleChange: preparation.changeIDs.count == 1,
                            scope: scope
                        )
                    }
                    result.supplierCreates += outcome.result.supplierCreates
                    result.supplierUpdates += outcome.result.supplierUpdates
                    result.categoryCreates += outcome.result.categoryCreates
                    result.categoryUpdates += outcome.result.categoryUpdates
                    result.productCreates += outcome.result.productCreates
                    result.productUpdates += outcome.result.productUpdates
                    if outcome.projectedProduct { return result }
                }
            }

            _ = try? Self.withFreshScopedContext(
                modelContainer: modelContainer,
                scope: scope,
                defaults: defaults
            ) { context -> SupabaseCatalogBaselineCommitResult? in
                let finalSnapshot = try LocalPendingChangeSnapshotProvider(context: context)
                    .loadSnapshot(ownerUserID: ownerUserID, storeIdentity: scope.storeIdentity)
                guard finalSnapshot.pendingCatalogChangeCount == 0,
                      finalSnapshot.blockedCount == 0,
                      finalSnapshot.staleBaselineCount == 0,
                      finalSnapshot.sentCount == 0,
                      !finalSnapshot.isCapped else { return nil }
                return try SupabaseCatalogBaselineWriter().commitLatestBaseline(
                    context: context,
                    ownerUserUUID: ownerUserID,
                    writerLeaseHeld: true,
                    validateBeforeSave: {}
                )
            }
            return result
        }.value
    }

    nonisolated private static func pendingCatalogChanges(
        context: ModelContext,
        ownerUserID: UUID,
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> [LocalPendingChange] {
        let owner = ownerUserID.uuidString.lowercased()
        let pending = LocalPendingChangeStatus.pending.rawValue
        let descriptor = FetchDescriptor<LocalPendingChange>(
            predicate: #Predicate<LocalPendingChange> { change in
                change.ownerUserID == owner && change.statusRaw == pending
            },
            sortBy: [
                SortDescriptor(\.updatedAt, order: .forward),
                SortDescriptor(\.changeID, order: .forward)
            ]
        )
        let resolved = try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context)
        return try context.fetch(descriptor).filter {
            $0.entityKind.isCatalogKind && !resolved.contains($0.changeID)
                && LocalPendingChangeScopeMatcher.matches(
                    $0,
                    ownerUserID: ownerUserID,
                    accountHash: scope.accountHash,
                    storeIdentity: scope.storeIdentity
                )
        }
    }

    nonisolated private struct CatalogPushOutcome: Sendable {
        var result: SyncCatalogPushResult
        var projectedProduct = false
        var supplierIDs: [UUID] = []
        var categoryIDs: [UUID] = []
        var productIDs: [UUID] = []
        var supplierTombstoneIDs: [UUID] = []
        var categoryTombstoneIDs: [UUID] = []
        var productTombstoneIDs: [UUID] = []
        var changeIDs: [String] = []
    }

    nonisolated private enum CatalogPushError: Error, Sendable, Equatable {
        case responseMismatch
        case invalidIdempotencyKey
        case nonCanonicalCatalogText(CatalogTextField)
        case unresolvedReference(String)
        case rejectedRequiresReview
        case conditionalWriteUnconfirmed
        case priorUnsealedOutcomeUnconfirmed
    }

    nonisolated private enum CatalogEntityReference: Sendable {
        case supplier(PersistentIdentifier)
        case category(PersistentIdentifier)
        case product(PersistentIdentifier)
    }

    nonisolated private enum CatalogRemoteCall: Codable, Sendable {
        case createSupplier(SyncAutomaticSupplierCreatePayload)
        case updateSupplier(UUID, SyncAutomaticSupplierUpdatePayload)
        case createCategory(SyncAutomaticCategoryCreatePayload)
        case updateCategory(UUID, SyncAutomaticCategoryUpdatePayload)
        case createProduct(SyncAutomaticProductCreatePayload)
        case updateProduct(UUID, SyncAutomaticProductUpdatePayload)
        case conditionalProductV2(ConditionalProductCall)
        case versionedProductArchive(UUID, String, SyncCatalogConditionalVersion)
        case versionedProductEdit(ConditionalProductCall)
    }

    nonisolated private struct ConditionalProductCall: Codable, Sendable {
        let schemaVersion: Int
        let id: UUID
        let ownerUserID: UUID
        let shopID: UUID
        let expectedVersion: SyncCatalogConditionalVersion
        let changedFields: [String]
        let values: CatalogConflictProductValues
        var assignedParentIDs: [String]?
        var operation: CatalogProductOperation?

        // The persisted Save receipt names the intent BEFORE related creates
        // receive IDs. Never rewrite that receipt or the pending fingerprint.
        func matchesSavedIntent(_ hash: String?) -> Bool {
            var saved = values
            for field in assignedParentIDs ?? [] {
                guard changedFields.contains(field) else { return false }
                switch field {
                case "supplierID" where saved.supplierID != nil: saved.supplierID = nil
                case "categoryID" where saved.categoryID != nil: saved.categoryID = nil
                default: return false
                }
            }
            return saved.fingerprint == hash
        }
    }

    nonisolated private struct ProductVersionLookup: Error {
        let pending: LocalPendingChangeCASToken
        let id: UUID
    }

    nonisolated private struct ObservedProduct: Sendable {
        let pending: LocalPendingChangeCASToken
        let row: RemoteInventoryProductRow
    }

    nonisolated private enum CatalogMutationAction: Sendable {
        case requiresReview
        case acknowledgeLocalOnly
        case remote(CatalogRemoteCall)
    }

    nonisolated private enum CatalogReadBack: Sendable {
        case supplier(RemoteInventorySupplierRow)
        case category(RemoteInventoryCategoryRow)
        case product(RemoteInventoryProductRow)
    }

    nonisolated private struct PreparedCatalogMutation: Sendable {
        let pending: LocalPendingChangeCASToken
        let entity: CatalogEntityReference?
        let businessFingerprint: String?
        let action: CatalogMutationAction
        let isCreate: Bool
        let isTombstone: Bool
    }

    nonisolated private struct StoredCatalogMutation: Codable {
        let call: CatalogRemoteCall
        let businessFingerprint: String?
        let isCreate: Bool
        let isTombstone: Bool
    }

    // This local outcome is never inferred from an HTTP error or SQLSTATE.
    // Accept it only for the corresponding immutable, scoped conditional call.
    nonisolated private static let versionMiss = "catalog_version_miss_v1"
    nonisolated static func validRejection(_ code: String, sealedBody: String?) -> Bool {
        if SyncCatalogWriteRejectedWithoutCommit.classify(code) != nil { return true }
        guard code == versionMiss || code == "catalog_receipt_stale_v1", let sealedBody,
              let envelope = try? JSONDecoder().decode(
                LocalPendingBusinessAttemptStore.Envelope<StoredCatalogMutation>.self, from: Data(sealedBody.utf8)),
              let request = conditionalRequest(envelope.payload.call, rejection: code),
              (code == versionMiss && request.operation == nil)
                || (code == "catalog_receipt_stale_v1" &&
                    request.operation?.id.uuidString.lowercased() == envelope.pending.changeID),
              request.schemaVersion == 2, request.expectedVersion.expectedDeletedAt == nil,
              SyncCatalogConditionalVersion.isValidTimestamp(request.expectedVersion.expectedUpdatedAt),
              request.ownerUserID.uuidString.lowercased() == envelope.pending.ownerUserID,
              request.shopID.uuidString.lowercased() == envelope.pending.storeId,
              request.id.uuidString.lowercased() == envelope.pending.entityRemoteIDRaw,
              request.values.fingerprint == envelope.payload.businessFingerprint,
              request.matchesSavedIntent(envelope.pending.intendedFingerprintHash),
              envelope.pending.baselineFingerprintHash != nil else { return false }
        return true
    }

    // A server event can arrive before the first receipt (including when
    // the response was lost). Only the sealed operation can disambiguate it.
    // This check grants neither acknowledgement nor permission to apply a row.
    nonisolated static func hasReceiptedEdit(changeID: String, product: UUID,
        scope: Task126VerifiedOwnerStoreScope, context: ModelContext) throws -> Bool {
        guard let change = try fetchPendingChange(changeID: changeID, context: context),
              change.status == .pending, change.entityKind == .product, change.operation == .update,
              change.entityRemoteID == product,
              LocalPendingChangeScopeMatcher.matches(change, ownerUserID: scope.ownerUserID,
                accountHash: scope.accountHash, storeIdentity: scope.storeIdentity),
              let stored = try LocalPendingBusinessAttemptStore.load(StoredCatalogMutation.self,
                change: change, kind: "catalog", context: context, scope: scope),
              let request = conditionalRequest(stored.call, rejection: "catalog_receipt_stale_v1"),
              request.id == product, request.ownerUserID == scope.ownerUserID, request.shopID == scope.shopID,
              request.operation?.device == scope.deviceInstallID,
              let entry = try LocalPendingBusinessAttemptStore.entry(changeID: changeID, context: context),
              validRejection("catalog_receipt_stale_v1", sealedBody: entry.metadataPayloadJSON) else {
            return false
        }
        return true
    }

    nonisolated private static func conditionalRequest(
        _ call: CatalogRemoteCall, rejection: String
    ) -> ConditionalProductCall? {
        switch call {
        case .versionedProductEdit(let request): return request
        case .conditionalProductV2(let request) where rejection == "catalog_receipt_stale_v1": return request
        default: return nil
        }
    }

    nonisolated private static func invalidTextDiagnostic(changeID: String, error: CatalogTextValidationError) -> String {
        "invalidCatalogText:\(changeID):\(error.field.rawValue):\(error.reason.rawValue)"
    }

    nonisolated private struct IsolatedCatalogRelations {
        var supplierIDs: Set<PersistentIdentifier> = []
        var categoryIDs: Set<PersistentIdentifier> = []
    }

    nonisolated private static func unresolvedRejectedRelations(
        changeIDs: Set<String>, context: ModelContext
    ) throws -> IsolatedCatalogRelations {
        var result = IsolatedCatalogRelations()
        for changeID in changeIDs {
            guard let change = try fetchPendingChange(changeID: changeID, context: context) else { continue }
            switch change.entityKind {
            case .supplier:
                if let supplier = try findSupplier(for: change, context: context), supplier.remoteID == nil {
                    result.supplierIDs.insert(supplier.persistentModelID)
                }
            case .productCategory:
                if let category = try findCategory(for: change, context: context), category.remoteID == nil {
                    result.categoryIDs.insert(category.persistentModelID)
                }
            default: break
            }
        }
        return result
    }

    nonisolated private static func isolatedReference(
        in stored: StoredCatalogMutation, change: LocalPendingChange,
        isolatedRelations: IsolatedCatalogRelations, context: ModelContext
    ) throws -> String? {
        guard !isolatedRelations.supplierIDs.isEmpty || !isolatedRelations.categoryIDs.isEmpty,
              change.entityKind == .product, !stored.isTombstone,
              let product = try findProduct(for: change, context: context) else { return nil }
        let fields = Set(change.changedFields.map(normalizedProductChangedField))
        let supplierOmitted: Bool
        let categoryOmitted: Bool
        switch stored.call {
        case .createProduct(let payload):
            supplierOmitted = payload.supplierID == nil
            categoryOmitted = payload.categoryID == nil
        case .versionedProductEdit(let request):
            supplierOmitted = request.changedFields.contains("supplierID") && request.values.supplierID == nil
            categoryOmitted = request.changedFields.contains("categoryID") && request.values.categoryID == nil
        case .updateProduct(_, let payload):
            supplierOmitted = fields.contains("supplier") && payload.supplierID == nil
            categoryOmitted = fields.contains("category") && payload.categoryID == nil
        default: return nil
        }
        // A known reference belongs to the sealed request, not today's body.
        // Suspend only ambiguity involving this invocation's rejected unresolved relation.
        if supplierOmitted, let supplier = product.supplier,
           isolatedRelations.supplierIDs.contains(supplier.persistentModelID) { return "supplier" }
        if categoryOmitted, let category = product.category,
           isolatedRelations.categoryIDs.contains(category.persistentModelID) { return "category" }
        return nil
    }

    nonisolated private static func withFreshScopedContext<Result>(
        modelContainer: ModelContainer,
        scope: Task126VerifiedOwnerStoreScope,
        defaults: UserDefaults,
        _ body: (ModelContext) throws -> Result
    ) throws -> Result {
        try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
            scope,
            defaults: defaults
        ) {
            try Task126OwnerStoreGate.validateLocalMutationContainerWithLeaseHeld(
                modelContainer
            )
            let context = ModelContext(modelContainer)
            context.autosaveEnabled = false
            let result = try body(context)
            Task126OwnerStoreGate.finishAcceptedLocalWriteWithLeaseHeld(modelContainer)
            return result
        }
    }

    nonisolated private static func fetchPendingChange(
        changeID: String,
        context: ModelContext
    ) throws -> LocalPendingChange? {
        var descriptor = FetchDescriptor<LocalPendingChange>(
            predicate: #Predicate<LocalPendingChange> { $0.changeID == changeID }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    nonisolated private static func prepareMutation(
        changeID: String, context: ModelContext, ownerUserID: UUID,
        scope: Task126VerifiedOwnerStoreScope, isolatedRelations: IsolatedCatalogRelations,
        checksVersion: Bool, usesReceipts: Bool, observed: ObservedProduct?
    ) throws -> PreparedCatalogMutation? {
        guard let change = try fetchPendingChange(changeID: changeID, context: context),
              change.status == .pending,
              LocalPendingChangeScopeMatcher.matches(change, ownerUserID: ownerUserID,
                accountHash: scope.accountHash, storeIdentity: scope.storeIdentity) else { return nil }
        if let observed, !observed.pending.matches(change) { return nil }
        let resolved = try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context)
        guard !resolved.contains(changeID) else { return nil }
        guard try !ManualPendingAtomicRequestStore.blockingChangeIDs(context: context, scope: scope).contains(changeID) else {
            throw CatalogPushError.priorUnsealedOutcomeUnconfirmed
        }
        let predecessors = try context.fetch(FetchDescriptor<LocalPendingChange>()).filter {
            $0.changeID != changeID && !$0.status.isTerminal && !resolved.contains($0.changeID)
                && $0.logicalKey == change.logicalKey && $0.entityKindRaw == change.entityKindRaw
                && ($0.createdAt < change.createdAt || ($0.createdAt == change.createdAt && $0.changeID < changeID))
        }
        guard predecessors.isEmpty else { throw CatalogPushError.unresolvedReference("catalogRevision") }
        if try LocalPendingBusinessAttemptStore.rejectionProof(change: change, context: context, scope: scope) != nil {
            throw CatalogPushError.rejectedRequiresReview
        }
        if let stored = try LocalPendingBusinessAttemptStore.load(StoredCatalogMutation.self,
            change: change, kind: "catalog", context: context, scope: scope) {
            // Do not turn an older, possibly committed unconditional request
            // into a new PATCH against a later version, or rebuild its seal.
            if checksVersion, case .updateProduct = stored.call {
                throw CatalogPushError.priorUnsealedOutcomeUnconfirmed
            }
            if let field = try isolatedReference(in: stored, change: change,
                isolatedRelations: isolatedRelations, context: context) {
                throw CatalogPushError.unresolvedReference(field)
            }
            let entity: CatalogEntityReference?
            switch change.entityKind {
            case .supplier: entity = try findSupplier(for: change, context: context).map { .supplier($0.persistentModelID) }
            case .productCategory: entity = try findCategory(for: change, context: context).map { .category($0.persistentModelID) }
            case .product: entity = try findProduct(for: change, context: context).map { .product($0.persistentModelID) }
            default: throw CatalogPushError.responseMismatch
            }
            return PreparedCatalogMutation(pending: LocalPendingChangeCASToken(change), entity: entity,
                businessFingerprint: stored.businessFingerprint, action: .remote(stored.call),
                isCreate: stored.isCreate, isTombstone: stored.isTombstone)
        }
        // An attempted legacy row without its original immutable request cannot
        // be reconstructed from today's product body. Preserve it for reconciliation
        // while the outer per-record loop continues independent work.
        let priorCatalogAttemptIsKnownAbsent = change.lastAttemptAt == nil
        guard priorCatalogAttemptIsKnownAbsent else { throw CatalogPushError.priorUnsealedOutcomeUnconfirmed }
        guard let fresh = try prepareFreshMutation(changeID: changeID, context: context,
            ownerUserID: ownerUserID, scope: scope) else { return nil }
        guard case .remote(var call) = fresh.action else { return fresh }
        if checksVersion, case .updateProduct(let id, let payload) = call, fresh.isTombstone {
            guard let observed else { throw ProductVersionLookup(pending: fresh.pending, id: id) }
            let row = observed.row
            guard change.operation == .delete, row.id == id, row.deletedAt == nil,
                  let deletedAt = payload.deletedAt,
                  let base = change.baseRemoteUpdatedAt,
                  let timestamp = SupabaseRemoteDateParser.parse(row.updatedAt),
                  abs(base.timeIntervalSince(timestamp)) < 0.000001,
                  CatalogConflictProductValues(row: row).fingerprint == change.baselineFingerprintHash else {
                change.status = .staleBaseline
                change.updatedAt = Date()
                try Task126OwnerStoreGate.saveTrackedLocalChangesWithLeaseHeld(context)
                return PreparedCatalogMutation(pending: LocalPendingChangeCASToken(change), entity: fresh.entity,
                    businessFingerprint: fresh.businessFingerprint, action: .requiresReview,
                    isCreate: false, isTombstone: true)
            }
            call = .versionedProductArchive(id, deletedAt,
                SyncCatalogConditionalVersion(expectedUpdatedAt: row.updatedAt, expectedDeletedAt: nil))
        }
        if checksVersion, case .updateProduct(let id, _) = call, !fresh.isTombstone {
            guard let observed else { throw ProductVersionLookup(pending: fresh.pending, id: id) }
            guard observed.row.id == id, let product = try findProduct(for: change, context: context),
                  product.remoteID == id else { throw CatalogPushError.responseMismatch }
            let values = CatalogConflictProductValues(product: product)
            let fields = change.changedFields.compactMap(CatalogConflictProductValues.canonicalField)
            let baseline = CatalogConflictProductValues(row: observed.row)
            var request = ConditionalProductCall(schemaVersion: 2, id: id,
                ownerUserID: ownerUserID, shopID: scope.shopID,
                expectedVersion: SyncCatalogConditionalVersion(expectedUpdatedAt: observed.row.updatedAt,
                    expectedDeletedAt: nil), changedFields: fields, values: values)
            if !request.matchesSavedIntent(change.intendedFingerprintHash) {
                let confirmed = try assignedParentIDs(for: change, product: product,
                    fields: fields, context: context, scope: scope)
                // A coalesced save can already contain the first parent's ID.
                // Seal only the projection reproducing the last saved intent.
                let candidates = confirmed.count == 2 ? confirmed.map { [$0] } + [confirmed] : [confirmed]
                for projection in candidates where !projection.isEmpty {
                    request.assignedParentIDs = projection
                    if request.matchesSavedIntent(change.intendedFingerprintHash) { break }
                }
            }
            guard !fields.isEmpty, fields.count == change.changedFields.count,
                  Set(fields).count == fields.count, observed.row.deletedAt == nil,
                  baseline.fingerprint == change.baselineFingerprintHash,
                  request.matchesSavedIntent(change.intendedFingerprintHash),
                  try baseline.overlay(values, fields: fields).fingerprint == values.fingerprint else {
                // No dispatch and no seal. Retain the intent and original base
                // for explicit review alongside the freshly observed cloud row.
                change.status = .staleBaseline
                change.updatedAt = Date()
                try Task126OwnerStoreGate.saveTrackedLocalChangesWithLeaseHeld(context)
                return PreparedCatalogMutation(pending: LocalPendingChangeCASToken(change), entity: fresh.entity,
                    businessFingerprint: fresh.businessFingerprint, action: .requiresReview,
                    isCreate: false, isTombstone: false)
            }
            // The server string retains microseconds lost by the local Date
            // projection. Seal it with the mask before the first PATCH.
            call = .versionedProductEdit(request)
        }
        #if DEBUG
        let b6Original = PilotCommitTrace.b6ObservationEnabled ? LocalPendingChangeCASToken(change) : nil
        #endif
        // Old attempts above retain their original bytes and dispatch vocabulary.
        if usesReceipts {
            switch call {
            case .versionedProductEdit(var request):
                request.operation = try CatalogProductOperation(changeID: change.changeID,
                    device: scope.deviceInstallID, date: change.priceEffectiveAt ?? change.updatedAt)
                call = .versionedProductEdit(request)
            case .conditionalProductV2(var request):
                request.operation = try CatalogProductOperation(changeID: change.changeID,
                    device: scope.deviceInstallID, date: change.priceEffectiveAt ?? change.updatedAt)
                call = .conditionalProductV2(request)
            default: break
            }
        }
        change.lastAttemptAt = Date()
        let token = LocalPendingChangeCASToken(change)
        try LocalPendingBusinessAttemptStore.seal(StoredCatalogMutation(call: call,
            businessFingerprint: fresh.businessFingerprint, isCreate: fresh.isCreate,
            isTombstone: fresh.isTombstone), pending: token, kind: "catalog", context: context, scope: scope,
            priorCatalogAttemptIsKnownAbsent: priorCatalogAttemptIsKnownAbsent)
        #if DEBUG
        if let b6Original { PilotCommitTrace.b6SourcePrepared(original: b6Original, sealed: token, scope: scope) }
        #endif
        return PreparedCatalogMutation(pending: token, entity: fresh.entity,
            businessFingerprint: fresh.businessFingerprint, action: .remote(call),
            isCreate: fresh.isCreate, isTombstone: fresh.isTombstone)
    }

    nonisolated private static func prepareFreshMutation(
        changeID: String,
        context: ModelContext,
        ownerUserID: UUID,
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> PreparedCatalogMutation? {
        guard let change = try fetchPendingChange(changeID: changeID, context: context),
              change.status == .pending,
              LocalPendingChangeScopeMatcher.matches(
                change,
                ownerUserID: ownerUserID,
                accountHash: scope.accountHash,
                storeIdentity: scope.storeIdentity
              ) else { return nil }
        let token = LocalPendingChangeCASToken(change)

        if let decision = try LocalCatalogConflictResolutionStore.successorDecision(changeID: changeID, context: context) {
            guard let expected = decision.successor, expected.matches(change),
                  case .selectedFields(let selected, let selectedFields) = decision.choice,
                  decision.remote.product.deletedAt == nil,
                  let product = try findProduct(for: change, context: context) else { throw CatalogPushError.responseMismatch }
            let values = try decision.remote.values.overlay(selected, fields: selectedFields)
            let fields = values.differingFields(from: decision.remote.values)
            guard !fields.isEmpty, LocalPendingChange.encodeChangedFields(fields) == change.changedFieldsRaw,
                  values.fingerprint == change.intendedFingerprintHash else { throw CatalogPushError.responseMismatch }
            return PreparedCatalogMutation(pending: token, entity: .product(product.persistentModelID),
                businessFingerprint: values.fingerprint,
                action: .remote(.conditionalProductV2(ConditionalProductCall(schemaVersion: 2,
                    id: decision.remote.product.id, ownerUserID: scope.ownerUserID, shopID: scope.shopID,
                    expectedVersion: SyncCatalogConditionalVersion(expectedUpdatedAt: decision.remote.product.updatedAt,
                        expectedDeletedAt: decision.remote.product.deletedAt), changedFields: fields, values: values))),
                isCreate: false, isTombstone: false)
        }

        switch change.entityKind {
        case .supplier:
            let supplier = try findSupplier(for: change, context: context)
            if change.operation == .delete {
                guard let remoteID = change.entityRemoteID
                        ?? remoteIDFromLogicalKey(change.logicalKey) else {
                    return change.logicalKey.hasPrefix("supplier:local:")
                        ? PreparedCatalogMutation(
                            pending: token,
                            entity: supplier.map { .supplier($0.persistentModelID) },
                            businessFingerprint: nil,
                            action: .acknowledgeLocalOnly,
                            isCreate: false,
                            isTombstone: true
                        )
                        : nil
                }
                return PreparedCatalogMutation(
                    pending: token,
                    entity: supplier.map { .supplier($0.persistentModelID) },
                    businessFingerprint: nil,
                    action: .remote(.updateSupplier(
                        remoteID,
                        SyncAutomaticSupplierUpdatePayload(deletedAt: timestamp(Date()))
                    )),
                    isCreate: false,
                    isTombstone: true
                )
            }
            guard let supplier else { return nil }
            try requireCanonical(supplier.name, field: .supplierName)
            let fingerprint = LocalPendingChangeLogicalKey.supplierFingerprintHash(supplier)
            if let remoteID = supplier.remoteID {
                return PreparedCatalogMutation(
                    pending: token,
                    entity: .supplier(supplier.persistentModelID),
                    businessFingerprint: fingerprint,
                    action: .remote(.updateSupplier(
                        remoteID,
                        SyncAutomaticSupplierUpdatePayload(name: supplier.name)
                    )),
                    isCreate: false,
                    isTombstone: false
                )
            }
            return PreparedCatalogMutation(
                pending: token,
                entity: .supplier(supplier.persistentModelID),
                businessFingerprint: fingerprint,
                action: .remote(.createSupplier(SyncAutomaticSupplierCreatePayload(
                    id: try deterministicCreateID(
                        token: token,
                        ownerUserID: ownerUserID,
                        shopID: scope.shopID,
                        entityKind: .supplier
                    ),
                    ownerUserID: ownerUserID,
                    shopID: scope.shopID,
                    name: supplier.name
                ))),
                isCreate: true,
                isTombstone: false
            )

        case .productCategory:
            let category = try findCategory(for: change, context: context)
            if change.operation == .delete {
                guard let remoteID = change.entityRemoteID
                        ?? remoteIDFromLogicalKey(change.logicalKey) else {
                    return change.logicalKey.hasPrefix("category:local:")
                        ? PreparedCatalogMutation(
                            pending: token,
                            entity: category.map { .category($0.persistentModelID) },
                            businessFingerprint: nil,
                            action: .acknowledgeLocalOnly,
                            isCreate: false,
                            isTombstone: true
                        )
                        : nil
                }
                return PreparedCatalogMutation(
                    pending: token,
                    entity: category.map { .category($0.persistentModelID) },
                    businessFingerprint: nil,
                    action: .remote(.updateCategory(
                        remoteID,
                        SyncAutomaticCategoryUpdatePayload(deletedAt: timestamp(Date()))
                    )),
                    isCreate: false,
                    isTombstone: true
                )
            }
            guard let category else { return nil }
            try requireCanonical(category.name, field: .categoryName)
            let fingerprint = LocalPendingChangeLogicalKey.categoryFingerprintHash(category)
            if let remoteID = category.remoteID {
                return PreparedCatalogMutation(
                    pending: token,
                    entity: .category(category.persistentModelID),
                    businessFingerprint: fingerprint,
                    action: .remote(.updateCategory(
                        remoteID,
                        SyncAutomaticCategoryUpdatePayload(name: category.name)
                    )),
                    isCreate: false,
                    isTombstone: false
                )
            }
            return PreparedCatalogMutation(
                pending: token,
                entity: .category(category.persistentModelID),
                businessFingerprint: fingerprint,
                action: .remote(.createCategory(SyncAutomaticCategoryCreatePayload(
                    id: try deterministicCreateID(
                        token: token,
                        ownerUserID: ownerUserID,
                        shopID: scope.shopID,
                        entityKind: .productCategory
                    ),
                    ownerUserID: ownerUserID,
                    shopID: scope.shopID,
                    name: category.name
                ))),
                isCreate: true,
                isTombstone: false
            )

        case .product:
            let product = try findProduct(for: change, context: context)
            if change.operation == .delete {
                guard let remoteID = change.entityRemoteID
                        ?? remoteIDFromLogicalKey(change.logicalKey) else {
                    return change.logicalKey.hasPrefix("product:local:")
                        ? PreparedCatalogMutation(
                            pending: token,
                            entity: product.map { .product($0.persistentModelID) },
                            businessFingerprint: nil,
                            action: .acknowledgeLocalOnly,
                            isCreate: false,
                            isTombstone: true
                        )
                        : nil
                }
                return PreparedCatalogMutation(
                    pending: token,
                    entity: product.map { .product($0.persistentModelID) },
                    businessFingerprint: nil,
                    action: .remote(.updateProduct(remoteID, makeProductTombstonePayload())),
                    isCreate: false,
                    isTombstone: true
                )
            }
            guard let product else { return nil }
            let fields = Set(change.changedFields.map(normalizedProductChangedField))
            if product.remoteID == nil || fields.contains("supplier") {
                if let supplier = product.supplier, supplier.remoteID == nil {
                    throw CatalogPushError.unresolvedReference("supplier")
                }
            }
            if product.remoteID == nil || fields.contains("category") {
                if let category = product.category, category.remoteID == nil {
                    throw CatalogPushError.unresolvedReference("category")
                }
            }
            try requireCanonical(product)
            let fingerprint = LocalPendingChangeLogicalKey.productFingerprintHash(product)
            if let remoteID = product.remoteID {
                return PreparedCatalogMutation(
                    pending: token,
                    entity: .product(product.persistentModelID),
                    businessFingerprint: fingerprint,
                    action: .remote(.updateProduct(
                        remoteID,
                        makeProductUpdatePayload(product, changedFields: change.changedFields)
                    )),
                    isCreate: false,
                    isTombstone: false
                )
            }
            return PreparedCatalogMutation(
                pending: token,
                entity: .product(product.persistentModelID),
                businessFingerprint: fingerprint,
                action: .remote(.createProduct(makeProductCreatePayload(
                    product,
                    id: try deterministicCreateID(
                        token: token,
                        ownerUserID: ownerUserID,
                        shopID: scope.shopID,
                        entityKind: .product
                    ),
                    ownerUserID: ownerUserID,
                    shopID: scope.shopID
                ))),
                isCreate: true,
                isTombstone: false
            )

        case .productPrice, .historySession, .importBatch:
            return nil
        }
    }

    nonisolated private static func execute(
        _ call: CatalogRemoteCall,
        remote: any SyncAutomaticCatalogRemoteWriting,
        scope: Task126VerifiedOwnerStoreScope,
        defaults: UserDefaults
    ) async throws -> CatalogReadBack {
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let readBack: CatalogReadBack
        switch call {
        case .createSupplier(let payload):
            let rows = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.createSuppliers([payload])
            }
            guard rows.count == 1, let row = rows.first, row.id == payload.id else {
                throw CatalogPushError.responseMismatch
            }
            readBack = .supplier(row)
        case .updateSupplier(let id, let payload):
            let row = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.updateSupplier(id: id, payload: payload)
            }
            guard row.id == id else { throw CatalogPushError.responseMismatch }
            readBack = .supplier(row)
        case .createCategory(let payload):
            let rows = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.createCategories([payload])
            }
            guard rows.count == 1, let row = rows.first, row.id == payload.id else {
                throw CatalogPushError.responseMismatch
            }
            readBack = .category(row)
        case .updateCategory(let id, let payload):
            let row = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.updateCategory(id: id, payload: payload)
            }
            guard row.id == id else { throw CatalogPushError.responseMismatch }
            readBack = .category(row)
        case .createProduct(let payload):
            let rows = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.createProducts([payload])
            }
            if rows.isEmpty, let reader = remote as? any SyncVersionedCatalogRemote {
                // INSERT ... ON CONFLICT DO NOTHING. Never overwrite an
                // intervening edit on replay. The deterministic per-operation
                // ID, scope and *complete* sealed create body must still match.
                try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
                let existing = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                    try await reader.fetchCatalogByIDs(supplierIDs: [], categoryIDs: [], productIDs: [payload.id])
                }
                guard existing.products.count == 1, let row = existing.products.first,
                      row.ownerUserID == scope.ownerUserID, row.shopID == scope.shopID,
                      readBackMatches(.product(row), call: call) else {
                    throw CatalogPushError.conditionalWriteUnconfirmed
                }
                readBack = .product(row)
            } else {
                guard rows.count == 1, let row = rows.first, row.id == payload.id else {
                    throw CatalogPushError.responseMismatch
                }
                readBack = .product(row)
            }
        case .updateProduct(let id, let payload):
            let row = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.updateProduct(id: id, payload: payload)
            }
            guard row.id == id else { throw CatalogPushError.responseMismatch }
            readBack = .product(row)
        case .versionedProductArchive(let id, let deletedAt, let version):
            let rows = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.archiveProductConditionally(id: id, deletedAt: deletedAt, expectedVersion: version)
            }
            guard !rows.isEmpty else { throw CatalogPushError.conditionalWriteUnconfirmed }
            guard rows.count == 1, let row = rows.first, row.id == id else { throw CatalogPushError.responseMismatch }
            readBack = .product(row)
        case .conditionalProductV2(let request), .versionedProductEdit(let request):
            guard request.schemaVersion == 2, request.ownerUserID == scope.ownerUserID,
                  request.shopID == scope.shopID else { throw CatalogPushError.responseMismatch }
            if let operation = request.operation {
                guard let writer = remote as? any ReceiptedCatalogRemote else {
                    throw CatalogPushError.responseMismatch
                }
                let row = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                    try await writer.applyProduct(id: request.id, operation: operation,
                        payload: request.values.updatePayload, expectedVersion: request.expectedVersion,
                        changedFields: request.changedFields)
                }
                readBack = .product(row)
                break
            }
            let rows = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await remote.updateProductConditionally(id: request.id, payload: request.values.updatePayload,
                    expectedVersion: request.expectedVersion, changedFields: request.changedFields)
            }
            // Only a definitive empty result for a new edit can reach the
            // first-dispatch rejection journal. Replays with prior uncertainty
            // stay unconfirmed, even when this particular request matched zero.
            if rows.isEmpty, case .versionedProductEdit = call {
                throw SyncCatalogWriteRejectedWithoutCommit(sqlstate: Self.versionMiss)
            }
            // Zero at replay does not establish that a previous execution did
            // not commit. It stays sealed and unconfirmed, with the same CAS.
            guard !rows.isEmpty else { throw CatalogPushError.conditionalWriteUnconfirmed }
            guard rows.count == 1, let row = rows.first, row.id == request.id else { throw CatalogPushError.responseMismatch }
            readBack = .product(row)
        }
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        switch readBack {
        case .supplier(let row):
            try Task126OwnerStoreGate.validateRemoteIdentity(
                ownerUserID: row.ownerUserID,
                shopID: row.shopID,
                scope: scope
            )
        case .category(let row):
            try Task126OwnerStoreGate.validateRemoteIdentity(
                ownerUserID: row.ownerUserID,
                shopID: row.shopID,
                scope: scope
            )
        case .product(let row):
            try Task126OwnerStoreGate.validateRemoteIdentity(
                ownerUserID: row.ownerUserID,
                shopID: row.shopID,
                scope: scope
            )
        }
        guard readBackMatches(readBack, call: call) else {
            throw CatalogPushError.responseMismatch
        }
        return readBack
    }

    nonisolated private static func readBackMatches(
        _ readBack: CatalogReadBack,
        call: CatalogRemoteCall
    ) -> Bool {
        switch (readBack, call) {
        case (.supplier(let row), .createSupplier(let payload)):
            return row.id == payload.id
                && SupabaseRemoteDateParser.parse(row.updatedAt) != nil
                && row.name == payload.name
                && SupabaseRemoteDateParser.parse(row.deletedAt) == nil
        case (.supplier(let row), .updateSupplier(_, let payload)):
            return SupabaseRemoteDateParser.parse(row.updatedAt) != nil
                && (payload.name == nil || row.name == payload.name)
                && (payload.deletedAt == nil
                    || SupabaseRemoteDateParser.parse(row.deletedAt) != nil)
        case (.category(let row), .createCategory(let payload)):
            return row.id == payload.id
                && SupabaseRemoteDateParser.parse(row.updatedAt) != nil
                && row.name == payload.name
                && SupabaseRemoteDateParser.parse(row.deletedAt) == nil
        case (.category(let row), .updateCategory(_, let payload)):
            return SupabaseRemoteDateParser.parse(row.updatedAt) != nil
                && (payload.name == nil || row.name == payload.name)
                && (payload.deletedAt == nil
                    || SupabaseRemoteDateParser.parse(row.deletedAt) != nil)
        case (.product(let row), .createProduct(let payload)):
            return row.id == payload.id
                && SyncCatalogConditionalVersion.isValidTimestamp(row.updatedAt)
                && SupabaseRemoteDateParser.parse(row.updatedAt) != nil
                && row.barcode == payload.barcode
                && row.itemNumber == payload.itemNumber
                && row.productName == payload.productName
                && row.secondProductName == payload.secondProductName
                && equal(row.purchasePrice, payload.purchasePrice)
                && equal(row.retailPrice, payload.retailPrice)
                && row.supplierID == payload.supplierID
                && row.categoryID == payload.categoryID
                && equal(row.stockQuantity, payload.stockQuantity)
                && row.deletedAt == nil
        case (.product(let row), .updateProduct(_, let payload)):
            return SupabaseRemoteDateParser.parse(row.updatedAt) != nil
                && (payload.barcode == nil || row.barcode == payload.barcode)
                && (payload.itemNumber == nil || row.itemNumber == payload.itemNumber)
                && (payload.productName == nil || row.productName == payload.productName)
                && (payload.secondProductName == nil
                    || row.secondProductName == payload.secondProductName)
                && (payload.purchasePrice == nil
                    || equal(row.purchasePrice, payload.purchasePrice))
                && (payload.retailPrice == nil
                    || equal(row.retailPrice, payload.retailPrice))
                && (payload.supplierID == nil || row.supplierID == payload.supplierID)
                && (payload.categoryID == nil || row.categoryID == payload.categoryID)
                && (payload.stockQuantity == nil
                    || equal(row.stockQuantity, payload.stockQuantity))
                && (payload.deletedAt == nil
                    || SupabaseRemoteDateParser.parse(row.deletedAt) != nil)
        case (.product(let row), .versionedProductArchive(let id, let deletedAt, _)):
            guard row.id == id, SupabaseRemoteDateParser.parse(row.updatedAt) != nil,
                  let expected = SupabaseRemoteDateParser.parse(deletedAt),
                  let actual = SupabaseRemoteDateParser.parse(row.deletedAt) else { return false }
            return actual == expected
        case (.product(let row), .conditionalProductV2(let request)),
             (.product(let row), .versionedProductEdit(let request)):
            guard row.id == request.id, row.ownerUserID == request.ownerUserID, row.shopID == request.shopID,
                  row.deletedAt == nil, SupabaseRemoteDateParser.parse(row.updatedAt) != nil else { return false }
            let actual = CatalogConflictProductValues(row: row)
            let differences = Set(actual.differingFields(from: request.values))
            return Set(request.changedFields).isDisjoint(with: differences)
        default:
            return false
        }
    }

    nonisolated private static func equal(_ lhs: Double?, _ rhs: Double?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (.some(let lhs), .some(let rhs)):
            return lhs.bitPattern == rhs.bitPattern
        default:
            return false
        }
    }

    /// Reconstruct only IDs assigned by acknowledged creates in this scope
    /// after the edit. Matching a display name alone cannot authorize an ID.
    nonisolated private static func assignedParentIDs(for edit: LocalPendingChange, product: Product,
        fields: [String], context: ModelContext, scope: Task126VerifiedOwnerStoreScope) throws -> [String] {
        func confirmed(_ id: UUID, _ kind: LocalPendingChangeEntityKind, _ hash: String) throws -> Bool {
            let raw = id.uuidString.lowercased()
            let descriptor = FetchDescriptor<LocalPendingChange>(predicate: #Predicate { $0.entityRemoteIDRaw == raw })
            let matches = try context.fetch(descriptor).filter {
                $0.entityKind == kind && $0.operation == .create && $0.status == .acknowledged
                    && $0.intendedFingerprintHash == hash && $0.supersededByChangeID == nil
                    && $0.createdAt <= edit.updatedAt && $0.updatedAt >= edit.createdAt
                    && LocalPendingChangeScopeMatcher.matches($0, ownerUserID: scope.ownerUserID,
                        accountHash: scope.accountHash, storeIdentity: scope.storeIdentity)
            }
            guard matches.count == 1, let parent = matches.first else { return false }
            return try deterministicCreateID(token: LocalPendingChangeCASToken(parent),
                ownerUserID: scope.ownerUserID, shopID: scope.shopID, entityKind: kind) == id
        }
        var assigned: [String] = []
        if fields.contains("supplierID"), let supplier = product.supplier, let id = supplier.remoteID,
           try confirmed(id, .supplier, LocalPendingChangeLogicalKey.supplierFingerprintHash(supplier)) {
            assigned.append("supplierID")
        }
        if fields.contains("categoryID"), let category = product.category, let id = category.remoteID,
           try confirmed(id, .productCategory, LocalPendingChangeLogicalKey.categoryFingerprintHash(category)) {
            assigned.append("categoryID")
        }
        return assigned
    }

    nonisolated private static func applyReadBack(
        _ readBack: CatalogReadBack,
        mutation: PreparedCatalogMutation,
        context: ModelContext,
        ownerUserID: UUID,
        plan: SyncCatalogPushPlan,
        singleChange: Bool,
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> CatalogPushOutcome {
        if try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context).contains(mutation.pending.changeID) {
            // A stale completion never converts the local decision into ACK,
            // nor can it clean a later independent successor.
            return CatalogPushOutcome(result: SyncCatalogPushResult(plan: plan))
        }
        guard let change = try fetchPendingChange(
            changeID: mutation.pending.changeID,
            context: context
        ), LocalPendingChangeScopeMatcher.matches(
            change,
            ownerUserID: ownerUserID,
            accountHash: scope.accountHash,
            storeIdentity: scope.storeIdentity
        ) else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        let tokenMatches = mutation.pending.matches(change)
        let dependents = try pendingCatalogChanges(context: context, ownerUserID: ownerUserID, scope: scope).filter {
            $0.changeID != change.changeID && $0.logicalKey == mutation.pending.logicalKey
                && $0.entityKindRaw == mutation.pending.entityKindRaw && $0.lastAttemptAt == nil
                && $0.createdAt >= change.createdAt
                && $0.baselineFingerprintHash == mutation.pending.intendedFingerprintHash
        }
        var metadataAccepted = false
        var currentBusinessFingerprint: String?
        var outcome = CatalogPushOutcome(result: SyncCatalogPushResult(plan: plan))
        outcome.changeIDs = [mutation.pending.eventFingerprint]

        switch (readBack, mutation.entity) {
        case (.supplier(let row), .supplier(let id)):
            let supplier = try? Task126OwnerStoreGate.requireLocalModel(
                Supplier.self,
                id: id,
                in: context
            )
            currentBusinessFingerprint = supplier.map(
                LocalPendingChangeLogicalKey.supplierFingerprintHash
            )
            if let supplier, tokenMatches || mutation.isCreate {
                metadataAccepted = try mergeRemoteMetadata(row, into: supplier)
            }
            outcome.result.supplierCreates = mutation.isCreate ? 1 : 0
            outcome.result.supplierUpdates = mutation.isCreate ? 0 : 1
            outcome.supplierIDs = [row.id]
            if mutation.isTombstone { outcome.supplierTombstoneIDs = [row.id] }
            if mutation.isCreate, !tokenMatches {
                linkConcurrentCreate(change, remoteID: row.id, kind: .supplier)
            }

        case (.category(let row), .category(let id)):
            let category = try? Task126OwnerStoreGate.requireLocalModel(
                ProductCategory.self,
                id: id,
                in: context
            )
            currentBusinessFingerprint = category.map(
                LocalPendingChangeLogicalKey.categoryFingerprintHash
            )
            if let category, tokenMatches || mutation.isCreate {
                metadataAccepted = try mergeRemoteMetadata(row, into: category)
            }
            outcome.result.categoryCreates = mutation.isCreate ? 1 : 0
            outcome.result.categoryUpdates = mutation.isCreate ? 0 : 1
            outcome.categoryIDs = [row.id]
            if mutation.isTombstone { outcome.categoryTombstoneIDs = [row.id] }
            if mutation.isCreate, !tokenMatches {
                linkConcurrentCreate(change, remoteID: row.id, kind: .productCategory)
            }

        case (.product(let row), .product(let id)):
            let product = try? Task126OwnerStoreGate.requireLocalModel(
                Product.self,
                id: id,
                in: context
            )
            currentBusinessFingerprint = product.map(
                LocalPendingChangeLogicalKey.productFingerprintHash
            )
            if let product, tokenMatches || mutation.isCreate {
                metadataAccepted = try mergeRemoteMetadata(row, into: product)
            }
            outcome.result.productCreates = mutation.isCreate ? 1 : 0
            outcome.result.productUpdates = mutation.isCreate ? 0 : 1
            outcome.productIDs = [row.id]
            if mutation.isTombstone { outcome.productTombstoneIDs = [row.id] }
            if mutation.isCreate, !tokenMatches {
                linkConcurrentCreate(change, remoteID: row.id, kind: .product)
            }

        case (.supplier(let row), nil):
            outcome.result.supplierUpdates = 1
            outcome.supplierIDs = [row.id]
            if mutation.isTombstone { outcome.supplierTombstoneIDs = [row.id] }
            metadataAccepted = tokenMatches && (mutation.isTombstone || (mutation.isCreate && !dependents.isEmpty))
        case (.category(let row), nil):
            outcome.result.categoryUpdates = 1
            outcome.categoryIDs = [row.id]
            if mutation.isTombstone { outcome.categoryTombstoneIDs = [row.id] }
            metadataAccepted = tokenMatches && (mutation.isTombstone || (mutation.isCreate && !dependents.isEmpty))
        case (.product(let row), nil):
            outcome.result.productUpdates = 1
            outcome.productIDs = [row.id]
            if mutation.isTombstone { outcome.productTombstoneIDs = [row.id] }
            metadataAccepted = tokenMatches && (mutation.isTombstone || (mutation.isCreate && !dependents.isEmpty))
        default:
            throw CatalogPushError.responseMismatch
        }

        let businessMatches = mutation.isTombstone
            || currentBusinessFingerprint == mutation.businessFingerprint
        if tokenMatches, businessMatches || !dependents.isEmpty, metadataAccepted {
            // Bind this original intent to its verified typed ACK. Newly
            // created relations had no remote ID when the Save was captured.
            switch readBack {
            case .supplier(let row): change.entityRemoteID = row.id
            case .category(let row): change.entityRemoteID = row.id
            case .product(let row): change.entityRemoteID = row.id
            }
            change.status = .acknowledged
            change.updatedAt = Date()
            for dependent in dependents {
                // Only a proven response for the sealed predecessor advances
                // this dependent chain. Its new key and local body stay intact.
                let id: UUID
                let updatedAt: String?
                switch readBack {
                case .supplier(let row): id = row.id; updatedAt = row.updatedAt
                case .category(let row): id = row.id; updatedAt = row.updatedAt
                case .product(let row): id = row.id; updatedAt = row.updatedAt
                }
                dependent.entityRemoteID = id
                dependent.logicalKey = LocalPendingChangeLogicalKey.remoteEntity(kind: dependent.entityKind, remoteID: id)
                if dependent.operation == .create { dependent.operation = .update }
                dependent.baseRemoteUpdatedAt = SupabaseRemoteDateParser.parse(updatedAt)
                dependent.baselineFingerprintHash = mutation.businessFingerprint
            }
            try LocalPendingBusinessAttemptStore.remove(changeID: mutation.pending.changeID, context: context)
            switch readBack {
            case .supplier(let row): try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
            case .category(let row): try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
            case .product(let row):
                try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
                // Never promote unconfirmed or partly matching local data into a
                // manual preflight baseline. Check the entire acknowledged row.
                if singleChange, businessMatches, dependents.isEmpty, !mutation.isTombstone, !mutation.isCreate,
                   case .remote(let call) = mutation.action,
                   let manifest = Task126OwnerStoreGate.activeManifestWithLeaseHeld(context.container),
                   manifest.shopID == scope.shopID, manifest.accountHash == scope.accountHash,
                   manifest.storeIdentity == scope.storeIdentity, manifest.deviceIdentityHash == scope.deviceIdentityHash {
                    switch call {
                    case .versionedProductEdit(let request), .conditionalProductV2(let request):
                        if request.operation != nil, request.values.differingFields(from: .init(row: row)).isEmpty {
                            outcome.projectedProduct = try SupabaseCatalogBaselineReader()
                                .stageProductAcknowledgement(row, owner: ownerUserID, shop: scope.shopID, context: context)
                        }
                    default: break
                    }
                }
            }
        }
        try enqueueCatalogSyncEventWithLeaseHeld(
            context: context,
            ownerUserID: ownerUserID,
            outcome: outcome,
            scope: scope
        )
        try Task126OwnerStoreGate.saveTrackedLocalChangesWithLeaseHeld(context)
        #if DEBUG
        // Observation only after the original request's typed response and its
        // exact pending-row ACK have both passed the existing durable save.
        if tokenMatches, businessMatches || !dependents.isEmpty, metadataAccepted,
           case .product(let row) = readBack {
            PilotCommitTrace.b6SourceIdentityAcknowledged(pending: mutation.pending,
                remoteID: row.id, rawVersion: row.updatedAt, scope: scope, deletedAtRaw: row.deletedAt)
        }
        #endif
        return outcome
    }

    nonisolated private static func linkConcurrentCreate(
        _ change: LocalPendingChange,
        remoteID: UUID,
        kind: LocalPendingChangeEntityKind
    ) {
        change.entityRemoteID = remoteID
        change.logicalKey = LocalPendingChangeLogicalKey.remoteEntity(
            kind: kind,
            remoteID: remoteID
        )
        if change.status == .superseded {
            change.operation = .delete
            change.status = .pending
            change.changedFields = ["tombstone"]
        } else if change.operation == .create {
            change.operation = .update
            change.status = .pending
        }
        change.idempotencyKey = UUID().uuidString.lowercased()
        change.lastAttemptAt = nil
        change.updatedAt = Date()
    }

    nonisolated private static func mergeRemoteMetadata(
        _ row: RemoteInventorySupplierRow,
        into supplier: Supplier
    ) throws -> Bool {
        try mergeRemoteMetadata(
            remoteID: row.id,
            remoteUpdatedAt: SupabaseRemoteDateParser.parse(row.updatedAt),
            remoteDeletedAt: SupabaseRemoteDateParser.parse(row.deletedAt),
            currentRemoteID: supplier.remoteID,
            currentUpdatedAt: supplier.remoteUpdatedAt,
            currentDeletedAt: supplier.remoteDeletedAt
        ) { id, updatedAt, deletedAt in
            supplier.remoteID = id
            supplier.remoteUpdatedAt = updatedAt
            supplier.remoteDeletedAt = deletedAt
        }
    }

    nonisolated private static func mergeRemoteMetadata(
        _ row: RemoteInventoryCategoryRow,
        into category: ProductCategory
    ) throws -> Bool {
        try mergeRemoteMetadata(
            remoteID: row.id,
            remoteUpdatedAt: SupabaseRemoteDateParser.parse(row.updatedAt),
            remoteDeletedAt: SupabaseRemoteDateParser.parse(row.deletedAt),
            currentRemoteID: category.remoteID,
            currentUpdatedAt: category.remoteUpdatedAt,
            currentDeletedAt: category.remoteDeletedAt
        ) { id, updatedAt, deletedAt in
            category.remoteID = id
            category.remoteUpdatedAt = updatedAt
            category.remoteDeletedAt = deletedAt
        }
    }

    nonisolated private static func mergeRemoteMetadata(
        _ row: RemoteInventoryProductRow,
        into product: Product
    ) throws -> Bool {
        // Catalog push never owns primary-image metadata. A concurrent image
        // replace/remove therefore cannot be undone by a stale catalog row.
        try mergeRemoteMetadata(
            remoteID: row.id,
            remoteUpdatedAt: SupabaseRemoteDateParser.parse(row.updatedAt),
            remoteDeletedAt: SupabaseRemoteDateParser.parse(row.deletedAt),
            currentRemoteID: product.remoteID,
            currentUpdatedAt: product.remoteUpdatedAt,
            currentDeletedAt: product.remoteDeletedAt
        ) { id, updatedAt, deletedAt in
            product.remoteID = id
            product.remoteUpdatedAt = updatedAt
            product.remoteDeletedAt = deletedAt
        }
    }

    nonisolated private static func mergeRemoteMetadata(
        remoteID: UUID,
        remoteUpdatedAt: Date?,
        remoteDeletedAt: Date?,
        currentRemoteID: UUID?,
        currentUpdatedAt: Date?,
        currentDeletedAt: Date?,
        apply: (UUID, Date?, Date?) -> Void
    ) throws -> Bool {
        if let currentRemoteID, currentRemoteID != remoteID {
            throw Task126OwnerStoreGateError.localRemoteConflictRequiresReview
        }
        if let currentUpdatedAt, let remoteUpdatedAt {
            if currentUpdatedAt > remoteUpdatedAt { return false }
            if currentUpdatedAt == remoteUpdatedAt,
               currentDeletedAt != remoteDeletedAt {
                return false
            }
        }
        apply(remoteID, remoteUpdatedAt ?? currentUpdatedAt, remoteDeletedAt)
        return true
    }

    nonisolated private static func enqueueCatalogSyncEventWithLeaseHeld(
        context: ModelContext,
        ownerUserID: UUID,
        outcome: CatalogPushOutcome,
        scope: Task126VerifiedOwnerStoreScope
    ) throws {
        guard outcome.result.totalChanged > 0 else { return }
        let supplierTombstoneIDs = Set(outcome.supplierTombstoneIDs)
        let categoryTombstoneIDs = Set(outcome.categoryTombstoneIDs)
        let tombstoneIDs = Set(outcome.productTombstoneIDs)
        let nonTombstoneSupplierIDs = outcome.supplierIDs.filter { !supplierTombstoneIDs.contains($0) }
        let nonTombstoneCategoryIDs = outcome.categoryIDs.filter { !categoryTombstoneIDs.contains($0) }
        let nonTombstoneProductIDs = outcome.productIDs.filter { !tombstoneIDs.contains($0) }
        let eventType = nonTombstoneSupplierIDs.isEmpty &&
            nonTombstoneCategoryIDs.isEmpty &&
            nonTombstoneProductIDs.isEmpty &&
            (!outcome.supplierTombstoneIDs.isEmpty ||
                !outcome.categoryTombstoneIDs.isEmpty ||
                !outcome.productTombstoneIDs.isEmpty) ? "catalog_tombstone" : "catalog_changed"
        let entityIDs = try AutomaticSyncEventOutboxWriter.entityIDs([
            "supplier_ids": outcome.supplierIDs,
            "category_ids": outcome.categoryIDs,
            "product_ids": outcome.productIDs
        ])
        try AutomaticSyncEventOutboxWriter.enqueueWithValidatedScopeLeaseHeld(
            context: context,
            ownerUserID: ownerUserID,
            domain: "catalog",
            eventType: eventType,
            changedCount: outcome.result.totalChanged,
            entityIDs: entityIDs,
            metadata: .object([
                "source": .string("ios")
            ]),
            source: "ios_catalog_automatic_push",
            entityIDsShape: "supplier_ids:count=\(outcome.supplierIDs.count);category_ids:count=\(outcome.categoryIDs.count);product_ids:count=\(outcome.productIDs.count)",
            metadataShape: "source=ios_catalog_automatic_push;suppliers=\(outcome.result.supplierCreates + outcome.result.supplierUpdates);categories=\(outcome.result.categoryCreates + outcome.result.categoryUpdates);products=\(outcome.result.productCreates + outcome.result.productUpdates);supplierTombstones=\(outcome.supplierTombstoneIDs.count);categoryTombstones=\(outcome.categoryTombstoneIDs.count);productTombstones=\(outcome.productTombstoneIDs.count)",
            clientEventFingerprint: catalogEventFingerprint(
                eventType: eventType,
                outcome: outcome
            ),
            scope: scope
        )
    }

    nonisolated private static func catalogEventFingerprint(
        eventType: String,
        outcome: CatalogPushOutcome
    ) -> String {
        [
            outcome.result.plan?.idempotencyKey ?? "catalog:unknown",
            "event:\(eventType)",
            "changes:\(outcome.changeIDs.sorted().joined(separator: ","))",
            "suppliers:\(fingerprintIDs(outcome.supplierIDs))",
            "categories:\(fingerprintIDs(outcome.categoryIDs))",
            "products:\(fingerprintIDs(outcome.productIDs))",
            "supplierTombstones:\(fingerprintIDs(outcome.supplierTombstoneIDs))",
            "categoryTombstones:\(fingerprintIDs(outcome.categoryTombstoneIDs))",
            "productTombstones:\(fingerprintIDs(outcome.productTombstoneIDs))"
        ].joined(separator: "|")
    }

    nonisolated private static func fingerprintIDs(_ ids: [UUID]) -> String {
        ids.map { $0.uuidString.lowercased() }.sorted().joined(separator: ",")
    }

    nonisolated private static func findSupplier(for change: LocalPendingChange, context: ModelContext) throws -> Supplier? {
        if let remoteID = change.entityRemoteID ?? remoteIDFromLogicalKey(change.logicalKey) {
            return try fetchSupplier(remoteID: remoteID, context: context)
        }
        return try context.fetch(FetchDescriptor<Supplier>()).first {
            pendingKeys(for: $0).contains(change.logicalKey)
        }
    }

    nonisolated private static func findCategory(for change: LocalPendingChange, context: ModelContext) throws -> ProductCategory? {
        if let remoteID = change.entityRemoteID ?? remoteIDFromLogicalKey(change.logicalKey) {
            return try fetchCategory(remoteID: remoteID, context: context)
        }
        return try context.fetch(FetchDescriptor<ProductCategory>()).first {
            pendingKeys(for: $0).contains(change.logicalKey)
        }
    }

    nonisolated private static func findProduct(for change: LocalPendingChange, context: ModelContext) throws -> Product? {
        if let remoteID = change.entityRemoteID ?? remoteIDFromLogicalKey(change.logicalKey) {
            return try fetchProduct(remoteID: remoteID, context: context)
        }
        return try context.fetch(FetchDescriptor<Product>()).first {
            pendingKeys(for: $0).contains(change.logicalKey)
        }
    }

    nonisolated private static func apply(_ row: RemoteInventorySupplierRow, to supplier: Supplier) {
        supplier.remoteID = row.id
        supplier.remoteUpdatedAt = SupabaseRemoteDateParser.parse(row.updatedAt)
        supplier.remoteDeletedAt = SupabaseRemoteDateParser.parse(row.deletedAt)
    }

    nonisolated private static func apply(_ row: RemoteInventoryCategoryRow, to category: ProductCategory) {
        category.remoteID = row.id
        category.remoteUpdatedAt = SupabaseRemoteDateParser.parse(row.updatedAt)
        category.remoteDeletedAt = SupabaseRemoteDateParser.parse(row.deletedAt)
    }

    nonisolated private static func apply(_ row: RemoteInventoryProductRow, to product: Product) {
        product.remoteID = row.id
        product.remoteUpdatedAt = SupabaseRemoteDateParser.parse(row.updatedAt)
        product.remoteDeletedAt = SupabaseRemoteDateParser.parse(row.deletedAt)
    }

    nonisolated private static func makeProductCreatePayload(
        _ product: Product,
        id: UUID,
        ownerUserID: UUID,
        shopID: UUID?
    ) -> SyncAutomaticProductCreatePayload {
        SyncAutomaticProductCreatePayload(
            id: id,
            ownerUserID: ownerUserID,
            shopID: shopID,
            barcode: product.barcode,
            itemNumber: product.itemNumber,
            productName: product.productName,
            secondProductName: product.secondProductName,
            purchasePrice: product.purchasePrice,
            retailPrice: product.retailPrice,
            supplierID: product.supplier?.remoteID,
            categoryID: product.category?.remoteID,
            stockQuantity: product.stockQuantity
        )
    }

    nonisolated private static func requireCanonical(_ product: Product) throws {
        try requireCanonical(product.barcode, field: .barcode)
        try requireCanonicalOptional(
            product.itemNumber,
            field: .itemNumber,
            display: false
        )
        try requireCanonicalOptional(
            product.productName,
            field: .productName,
            display: true
        )
        try requireCanonicalOptional(
            product.secondProductName,
            field: .secondProductName,
            display: true
        )
    }

    nonisolated private static func requireCanonical(
        _ value: String,
        field: CatalogTextField
    ) throws {
        let normalized = try CatalogTextPolicy.validate(value, for: field).value
        guard scalarExactEqual(value, normalized) else {
            throw CatalogPushError.nonCanonicalCatalogText(field)
        }
    }

    nonisolated private static func requireCanonicalOptional(
        _ value: String?,
        field: CatalogTextField,
        display: Bool
    ) throws {
        guard let value else { return }
        let normalized = display
            ? try CatalogTextPersistenceBoundary.validatedOptionalDisplay(
                value,
                field: field
            )
            : try CatalogTextPersistenceBoundary.validatedOptionalStrict(
                value,
                field: field
            )
        guard let normalized, scalarExactEqual(value, normalized) else {
            throw CatalogPushError.nonCanonicalCatalogText(field)
        }
    }

    nonisolated private static func scalarExactEqual(
        _ lhs: String,
        _ rhs: String
    ) -> Bool {
        Array(lhs.unicodeScalars) == Array(rhs.unicodeScalars)
    }

    nonisolated private static func deterministicCreateID(
        token: LocalPendingChangeCASToken,
        ownerUserID: UUID,
        shopID: UUID,
        entityKind: LocalPendingChangeEntityKind
    ) throws -> UUID {
        let idempotencyKey = token.idempotencyKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idempotencyKey.isEmpty else {
            throw CatalogPushError.invalidIdempotencyKey
        }
        let material = [
            "catalog-create-v1",
            ownerUserID.uuidString.lowercased(),
            shopID.uuidString.lowercased(),
            entityKind.rawValue,
            idempotencyKey
        ].joined(separator: "|")
        var bytes = Array(SHA256.hash(data: Data(material.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    nonisolated private static func makeProductTombstonePayload() -> SyncAutomaticProductUpdatePayload {
        SyncAutomaticProductUpdatePayload(
            barcode: nil,
            itemNumber: nil,
            productName: nil,
            secondProductName: nil,
            purchasePrice: nil,
            retailPrice: nil,
            supplierID: nil,
            categoryID: nil,
            stockQuantity: nil,
            deletedAt: Self.timestamp(Date())
        )
    }

    nonisolated static func makeProductUpdatePayload(
        _ product: Product,
        changedFields: [String]
    ) -> SyncAutomaticProductUpdatePayload {
        let fields = Set(changedFields.map(normalizedProductChangedField))
        return SyncAutomaticProductUpdatePayload(
            barcode: fields.contains("barcode") ? product.barcode : nil,
            itemNumber: fields.contains("itemnumber") ? product.itemNumber : nil,
            productName: fields.contains("productname") ? product.productName : nil,
            secondProductName: fields.contains("secondproductname") ? product.secondProductName : nil,
            purchasePrice: fields.contains("purchaseprice") ? product.purchasePrice : nil,
            retailPrice: fields.contains("retailprice") ? product.retailPrice : nil,
            supplierID: fields.contains("supplier") ? product.supplier?.remoteID : nil,
            categoryID: fields.contains("category") ? product.category?.remoteID : nil,
            stockQuantity: fields.contains("stockquantity") ? product.stockQuantity : nil,
            deletedAt: fields.contains("tombstone") ? product.remoteDeletedAt.map(timestamp) : nil
        )
    }

    nonisolated private static func normalizedProductChangedField(_ field: String) -> String {
        switch field.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "suppliername":
            return "supplier"
        case "categoryname":
            return "category"
        default:
            return field.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    nonisolated private static func pendingKeys(for supplier: Supplier) -> Set<String> {
        Set([
            LocalPendingChangeLogicalKey.supplier(remoteID: supplier.remoteID, name: supplier.name),
            LocalPendingChangeLogicalKey.supplier(remoteID: nil, name: supplier.name)
        ])
    }

    nonisolated private static func isStoreCompatible(
        _ change: LocalPendingChange,
        storeIdentity: LocalStoreIdentity?
    ) -> Bool {
        guard let storeIdentity else { return true }
        return Task126OwnerStoreScope.normalizedStoreId(change.storeId) == storeIdentity.storeId
    }

    nonisolated private static func pendingKeys(for category: ProductCategory) -> Set<String> {
        Set([
            LocalPendingChangeLogicalKey.category(remoteID: category.remoteID, name: category.name),
            LocalPendingChangeLogicalKey.category(remoteID: nil, name: category.name)
        ])
    }

    nonisolated private static func pendingKeys(for product: Product) -> Set<String> {
        Set([
            LocalPendingChangeLogicalKey.product(remoteID: product.remoteID, barcode: product.barcode),
            LocalPendingChangeLogicalKey.product(remoteID: nil, barcode: product.barcode)
        ])
    }

    nonisolated private static func acknowledge(changeIDs: [String], changes: [LocalPendingChange]) {
        let ids = Set(changeIDs)
        let timestamp = Date()
        for change in changes where ids.contains(change.changeID) {
            change.status = .acknowledged
            change.updatedAt = timestamp
        }
    }

    nonisolated private static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
