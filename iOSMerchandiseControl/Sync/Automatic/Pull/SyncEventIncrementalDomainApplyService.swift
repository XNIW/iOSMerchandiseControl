import Foundation
import SwiftData

nonisolated enum SyncEventAtomicMutationProbePhase: Sendable {
    case afterCatalog
    case afterPrices
    case afterHistory
    case afterMutationsBeforeCommit
}

/// This capability only continues an already finalized generation. It never
/// asserts a new canonical digest proof or advances lastVerifiedAt. Only this
/// domain pipeline can construct its scope/cursor authority.
nonisolated final class SyncIncrementalContinuationReceipt: @unchecked Sendable, Equatable {
    private let identity: UUID
    private let scope: Task126VerifiedOwnerStoreScope
    private let controller: SyncStoreGenerationController
    private let container: ModelContainer
    private let defaults: UserDefaults
    private let generationLease: SyncStoreGenerationLease
    private let generationID: UUID
    private let fenceKey: String
    private let localCounts: SyncInventoryCountSnapshot
    private let syncType: RuntimeSyncExecutionType
    private let eventsFetched: Int
    private let eventsProcessed: Int
    private let totalApplied: Int
    private let watermarkBefore: Int64
    private let watermarkAfter: Int64
    private let cancellationPolicy: AutomaticSyncCancellationPolicy?
    private let cancellationToken: Int?

    fileprivate init(
        scope: Task126VerifiedOwnerStoreScope,
        controller: SyncStoreGenerationController,
        container: ModelContainer,
        defaults: UserDefaults,
        generationLease: SyncStoreGenerationLease,
        generationID: UUID,
        fenceKey: String,
        localCounts: SyncInventoryCountSnapshot,
        summary: SyncIncrementalPullSummary,
        identity: UUID = UUID(),
        cancellationPolicy: AutomaticSyncCancellationPolicy? = nil,
        cancellationToken: Int? = nil
    ) {
        self.identity = identity
        self.scope = scope
        self.controller = controller
        self.container = container
        self.defaults = defaults
        self.generationLease = generationLease
        self.generationID = generationID
        self.fenceKey = fenceKey
        self.localCounts = localCounts
        syncType = summary.syncType
        eventsFetched = summary.eventsFetched
        eventsProcessed = summary.eventsProcessed
        totalApplied = summary.totalApplied
        watermarkBefore = summary.watermarkBefore
        watermarkAfter = summary.watermarkAfter
        self.cancellationPolicy = cancellationPolicy
        self.cancellationToken = cancellationToken
    }

    static func == (lhs: SyncIncrementalContinuationReceipt, rhs: SyncIncrementalContinuationReceipt) -> Bool {
        lhs.identity == rhs.identity
            && lhs.cancellationToken == rhs.cancellationToken
            && lhs.cancellationPolicy === rhs.cancellationPolicy
    }

    func matches(_ summary: SyncIncrementalPullSummary) -> Bool {
        !summary.verifiedConvergence && !summary.requiresFullRecovery
            && summary.syncType == syncType
            && summary.eventsFetched == eventsFetched
            && summary.eventsProcessed == eventsProcessed
            && summary.totalApplied == totalApplied
            && summary.watermarkBefore == watermarkBefore
            && summary.watermarkAfter == watermarkAfter
    }

    func canFollow(_ prior: SyncIncrementalContinuationReceipt) -> Bool {
        scope == prior.scope && controller === prior.controller
            && container === prior.container && defaults === prior.defaults
            && generationLease == prior.generationLease && generationID == prior.generationID
            && fenceKey == prior.fenceKey && watermarkBefore == prior.watermarkAfter
    }

    /// Adds only the originating engine's cancellation guard to existing
    /// sealed authority; it cannot create a scope, cursor or domain proof.
    func guardedForRun(
        policy: AutomaticSyncCancellationPolicy,
        token: Int
    ) -> SyncIncrementalContinuationReceipt {
        SyncIncrementalContinuationReceipt(copying: self, policy: policy, token: token)
    }

    private init(
        copying receipt: SyncIncrementalContinuationReceipt,
        policy: AutomaticSyncCancellationPolicy, token: Int
    ) {
        identity = receipt.identity
        scope = receipt.scope
        controller = receipt.controller
        container = receipt.container
        defaults = receipt.defaults
        generationLease = receipt.generationLease
        generationID = receipt.generationID
        fenceKey = receipt.fenceKey
        localCounts = receipt.localCounts
        syncType = receipt.syncType
        eventsFetched = receipt.eventsFetched
        eventsProcessed = receipt.eventsProcessed
        totalApplied = receipt.totalApplied
        watermarkBefore = receipt.watermarkBefore
        watermarkAfter = receipt.watermarkAfter
        cancellationPolicy = policy
        cancellationToken = token
    }

    @MainActor
    func withValidatedAuthority<Result>(
        defaults consumerDefaults: UserDefaults,
        checkLocalCounts: Bool = true,
        operation: () throws -> Result
    ) throws -> Result {
        guard defaults === consumerDefaults,
              let cancellationPolicy, let cancellationToken,
              cancellationPolicy.isCurrent(token: cancellationToken) else {
            throw CancellationError()
        }
        return try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: defaults) {
            try validateScopeAndWorkWithLeaseHeld()
            // Consumption runs under a new lease. Check the persisted counts
            // again here before the state store accepts this continuation.
            if checkLocalCounts,
               try LocalDatabasePublicSummary.makeReconciliationAware(context: ModelContext(container)) != localCounts {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
            return try cancellationPolicy.withCurrentToken(cancellationToken, operation: operation)
        }
    }

    @MainActor
    fileprivate func validateScopeAndWorkWithLeaseHeld() throws {
        try Task.checkCancellation()
        try Task126OwnerStoreGate.validateRegisteredActiveContainerWithLeaseHeld(container)
        try controller.validateLease(generationLease)
        guard controller.modelContainer === container,
              controller.activeManifest?.generationID == generationID,
              try controller.isActiveRecoveryFinalized(scope: scope),
              !AccountBindingStore(defaults: defaults).hasPendingReplacementJournal,
              WatermarkStore(defaults: defaults).matchesRecoveryGeneration(
                generationID, watermark: watermarkAfter,
                scope: .init(ownerUserID: scope.ownerUserID, storeIdentity: scope.storeIdentity)
              ),
              ShopSyncRecoveryFenceStore(defaults: defaults).continuationScopeKey(
                accountHash: scope.accountHash, storeIdentity: scope.storeIdentity,
                deviceIdentityHash: scope.deviceIdentityHash, watermark: watermarkAfter,
                generationID: generationID
              ) == fenceKey,
              try SameScopeRecoveryActiveWorkInspector.isContinuationDrained(container: container) else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
    }
}

/// A complete observation with local work can defer an initial no-events
/// reconciliation to push, or retain a stable catalog rejection after push.
/// It cannot authorize continuation, convergence or readiness.
nonisolated final class SyncIncrementalLocalWorkDeferral: @unchecked Sendable, Equatable {
    private let identity = UUID()
    private let scope: Task126VerifiedOwnerStoreScope
    private let controller: SyncStoreGenerationController
    private let container: ModelContainer
    private let defaults: UserDefaults
    private let generationLease: SyncStoreGenerationLease
    private let generationID: UUID
    private let fenceKey: String
    private let watermark: Int64
    private let observedSummary: SyncIncrementalPullSummary
    private let receiptBlocked: Bool

    fileprivate init(scope: Task126VerifiedOwnerStoreScope, controller: SyncStoreGenerationController,
        container: ModelContainer, defaults: UserDefaults, generationLease: SyncStoreGenerationLease,
        generationID: UUID, fenceKey: String, summary: SyncIncrementalPullSummary, receiptBlocked: Bool = false) {
        self.receiptBlocked = receiptBlocked
        self.scope = scope
        self.controller = controller
        self.container = container
        self.defaults = defaults
        self.generationLease = generationLease
        self.generationID = generationID
        self.fenceKey = fenceKey
        watermark = summary.watermarkAfter
        var observed = summary
        observed.localWorkDeferral = nil
        observedSummary = observed
    }

    static func == (lhs: SyncIncrementalLocalWorkDeferral, rhs: SyncIncrementalLocalWorkDeferral) -> Bool {
        lhs.identity == rhs.identity
    }

    func isBound(to consumerDefaults: UserDefaults) -> Bool { defaults === consumerDefaults }

    func matches(_ summary: SyncIncrementalPullSummary) -> Bool {
        matchesRejectedCatalogWork(summary)
            && (receiptBlocked || (summary.eventsFetched == 0 && summary.eventsProcessed == 0))
            && summary.totalApplied == 0 && summary.watermarkBefore == watermark
            && summary.watermarkAfter == watermark
    }

    func matchesRejectedCatalogWork(_ summary: SyncIncrementalPullSummary) -> Bool {
        var observed = summary
        observed.localWorkDeferral = nil
        return observed == observedSummary
            && summary.requiresFullRecoveryReason == (receiptBlocked
                ? "sync_event_dirty_local" : "ordinary_continuation_local_work_pending")
            && !summary.verifiedConvergence && !summary.checkpointPublicationPending
            && summary.continuationReceipt == nil && summary.totalApplied == 0
    }

    @MainActor
    func validateForPush() throws {
        try Task.checkCancellation()
        try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: defaults) {
            try Task126OwnerStoreGate.validateRegisteredActiveContainerWithLeaseHeld(container)
            try controller.validateLease(generationLease)
            guard controller.modelContainer === container,
                  controller.activeManifest?.generationID == generationID,
                  try controller.isActiveRecoveryFinalized(scope: scope),
                  !AccountBindingStore(defaults: defaults).hasPendingReplacementJournal,
                  WatermarkStore(defaults: defaults).matchesRecoveryGeneration(generationID,
                    watermark: watermark, scope: .init(ownerUserID: scope.ownerUserID, storeIdentity: scope.storeIdentity)),
                  ShopSyncRecoveryFenceStore(defaults: defaults).continuationScopeKey(
                    accountHash: scope.accountHash, storeIdentity: scope.storeIdentity,
                    deviceIdentityHash: scope.deviceIdentityHash, watermark: watermark,
                    generationID: generationID) == fenceKey else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
        }
    }
}

/// Only immutable defaults-backed read dependencies cross the actor hop.
/// UserDefaults is thread-safe; copying WatermarkStore preserves its exact
/// injected defaults reference without marking the domain service Sendable.
private nonisolated final class SyncIncrementalContinuationReadDependencies: @unchecked Sendable {
    let defaults: UserDefaults
    let watermarkStore: WatermarkStore

    init(defaults: UserDefaults, watermarkStore: WatermarkStore) {
        self.defaults = defaults
        self.watermarkStore = watermarkStore
    }
}

private nonisolated struct SyncIncrementalContinuationGeneration: Sendable {
    let lease: SyncStoreGenerationLease
    let generationID: UUID
    let fenceKey: String
    let checkpoint: ShopSyncRecoveryCheckpoint
    let localVerification: ShopSyncRecoveryLocalVerificationReceipt
}

nonisolated struct SyncEventIncrementalDomainApplyService {
    private let eventFetcher: any SupabaseSyncEventIncrementalFetching
    private let remote: any SyncAutomaticIncrementalRemote
    private let defaults: UserDefaults
    private let watermarkStore: WatermarkStore
    private let statusStore: SyncEventApplyStatusStore
    private let limit: Int
    private let currentDeviceID: String?
    private let beforeAtomicMutationForTesting: (@Sendable () async throws -> Void)?
    private let atomicMutationProbeForTesting: (@Sendable (SyncEventAtomicMutationProbePhase) throws -> Void)?
    private let afterAtomicMutationForTesting: (@Sendable () async throws -> Void)?
    // Aggregate work across multiple valid events remains bounded separately.
    private static let entityIDBudget = 1_000
    private static let catalogEntityIDsPerEvent = 250
    private static let priceEntityIDsPerEvent = 250
    private static let historyEntityIDsPerEvent = 25
    private static let maximumEventScanPages = 512
    private static let maximumScannedEvents = 1_000
    private static let maximumEventScanEncodedBytes = 16 * 1_024 * 1_024

    init(
        eventFetcher: any SupabaseSyncEventIncrementalFetching,
        remote: any SyncAutomaticIncrementalRemote,
        defaults: UserDefaults = .standard,
        watermarkStore: WatermarkStore? = nil,
        limit: Int = 50,
        currentDeviceID: String? = nil,
        statusStore: SyncEventApplyStatusStore? = nil,
        beforeAtomicMutationForTesting: (@Sendable () async throws -> Void)? = nil,
        atomicMutationProbeForTesting: (@Sendable (SyncEventAtomicMutationProbePhase) throws -> Void)? = nil,
        afterAtomicMutationForTesting: (@Sendable () async throws -> Void)? = nil
    ) {
        self.eventFetcher = eventFetcher
        self.remote = remote
        self.defaults = defaults
        self.watermarkStore = watermarkStore ?? WatermarkStore(defaults: defaults)
        self.statusStore = statusStore ?? SyncEventApplyStatusStore(defaults: defaults)
        self.limit = max(1, min(limit, SupabaseSyncEventIncrementalLimits.maximumLimit))
        self.currentDeviceID = currentDeviceID
            ?? (try? DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID())
        self.beforeAtomicMutationForTesting = beforeAtomicMutationForTesting
        self.atomicMutationProbeForTesting = atomicMutationProbeForTesting
        self.afterAtomicMutationForTesting = afterAtomicMutationForTesting
    }

    func applyNextEvents(
        ownerUserID: UUID,
        modelContainer: ModelContainer,
        isAuthenticated: Bool,
        forceLightReconcile: Bool = false,
        continuationController: SyncStoreGenerationController? = nil
    ) async throws -> SyncIncrementalPullSummary {
        let totalStarted = mcNowMillis()
        guard isAuthenticated else {
            throw Task126OwnerStoreGateError.activeAccountMismatch
        }
        let scope: Task126VerifiedOwnerStoreScope
        if let currentScope = Task126OwnerStoreGate.currentAutomaticScope {
            guard currentScope.ownerUserID == ownerUserID else {
                throw Task126OwnerStoreGateError.scopeChanged
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(currentScope, defaults: defaults)
            scope = currentScope
        } else {
            scope = try Task126OwnerStoreGate.captureAutomaticScope(
                ownerUserID: ownerUserID,
                defaults: defaults
            )
        }
        let watermarkScope = WatermarkStore.Scope(
            ownerUserID: ownerUserID,
            storeIdentity: scope.storeIdentity
        )
        let mirroredWatermark: Int64
        let materialCheckpoint: WatermarkStore.MaterialCheckpoint?
        do {
            (mirroredWatermark, materialCheckpoint) = try await Task.detached {
                try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: self.defaults) {
                    try Task126OwnerStoreGate.validateCheckpointContainerWithLeaseHeld(modelContainer)
                    return (self.watermarkStore.watermark(for: watermarkScope),
                            try WatermarkStore.MaterialCheckpoint.read(in: ModelContext(modelContainer), scope: scope))
                }
            }.value
        } catch {
            guard let reason = boundedRecoveryReason(for: error) else { throw error }
            var summary = SyncIncrementalPullSummary.noWork(watermark: watermarkStore.watermark(for: watermarkScope))
            summary.requiresFullRecoveryReason = reason
            return summary
        }
        let watermarkBefore = max(mirroredWatermark, materialCheckpoint?.through ?? 0)
        if let materialCheckpoint, materialCheckpoint.through > mirroredWatermark {
            // Repair a lagging V6 mirror before any targeted read. The already
            // committed page must never run through the mutators a second time.
            guard materialCheckpoint.from == mirroredWatermark else {
                var summary = SyncIncrementalPullSummary.noWork(watermark: materialCheckpoint.through)
                summary.requiresFullRecoveryReason = "sync_event_scope_fence_missing"
                return summary
            }
            do {
                try await persistVerifiedWatermarkAdvance(
                    ownerUserID: ownerUserID, scope: scope, watermarkScope: watermarkScope,
                    from: mirroredWatermark, through: materialCheckpoint.through,
                    expectedScopeKey: materialCheckpoint.verifiedScopeKey
                )
            } catch ShopSyncRecoveryContractError.scopeFenceMissing {
                var summary = SyncIncrementalPullSummary.noWork(watermark: materialCheckpoint.through)
                summary.checkpointPublicationPending = true
                return summary
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                var summary = SyncIncrementalPullSummary.noWork(watermark: materialCheckpoint.through)
                summary.requiresFullRecoveryReason = reason
                return summary
            }
        }
        let controller = continuationController
        let continuationGeneration = try await captureContinuationGeneration(
            controller: controller, container: modelContainer, scope: scope,
            watermark: watermarkBefore
        )
        let eventFetchStarted = mcNowMillis()
        // Only the exact persisted C may enter this no-work optimization.
        // A later incremental W is ineligible, not a new recovery condition.
        if let controller, let generation = continuationGeneration,
           generation.checkpoint.maxEventID == watermarkBefore,
           let verifier = eventFetcher as? any ShopScopedIncrementalNoWorkVerifying {
            let noEvents: Bool
            do {
                noEvents = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                    try await verifier.hasNoEvents(ownerUserID: ownerUserID, scope: scope,
                        watermark: watermarkBefore, baselineCheckpoint: generation.checkpoint)
                }
            } catch ShopSyncRecoveryContractError.fullRecoveryRequired {
                try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
                var summary = SyncIncrementalPullSummary.noWork(watermark: watermarkBefore)
                summary.requiresFullRecoveryReason = "sync_event_backend_requires_full_recovery"
                summary.eventPageFetchMs = mcNowMillis() - eventFetchStarted
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            if noEvents {
                return try await verifyStableContinuation(ownerUserID: ownerUserID,
                    modelContainer: modelContainer, scope: scope, watermark: watermarkBefore,
                    controller: controller, generation: generation,
                    eventFetchMs: mcNowMillis() - eventFetchStarted, totalStarted: totalStarted)
            }
        }
        // Delta, an unsafe head, or an ineligible C keeps the original initial
        // checkpoint/preflight inside fetchSyncEventsAfter, before any apply.
        var scopedEvents: [RemoteSyncEventRow] = []
        var eventCursor = watermarkBefore
        var eventScanExhausted = true
        var eventScanEncodedBytes = 0
        eventScanLoop: for pageIndex in 0..<Self.maximumEventScanPages {
            try Task.checkCancellation()
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            let page: [RemoteSyncEventRow]
            do {
                page = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                    try await eventFetcher.fetchSyncEventsAfter(
                        ownerUserID: ownerUserID,
                        afterID: eventCursor,
                        limit: limit
                    )
                }
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
                var summary = SyncIncrementalPullSummary(
                    syncType: .eventIncremental,
                    eventsFetched: scopedEvents.count,
                    eventsProcessed: scopedEvents.count,
                    watermarkBefore: watermarkBefore,
                    watermarkAfter: watermarkBefore,
                    requiresFullRecoveryReason: reason
                )
                summary.eventPageFetchMs = mcNowMillis() - eventFetchStarted
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            guard page.count <= limit else {
                eventScanExhausted = true
                break eventScanLoop
            }
            var previousID = eventCursor
            for event in page {
                guard event.id > previousID else {
                    throw ShopSyncRecoveryContractError.nonMonotonicOrDuplicateID
                }
                try validateIncrementalReadIdentity(
                    ownerUserID: event.ownerUserID,
                    shopID: event.shopID,
                    scope: scope,
                    remote: eventFetcher
                )
                let encodedBytes = try JSONEncoder().encode(event).count
                let (nextBytes, overflow) = eventScanEncodedBytes.addingReportingOverflow(
                    encodedBytes
                )
                guard !overflow,
                      scopedEvents.count < Self.maximumScannedEvents,
                      nextBytes <= Self.maximumEventScanEncodedBytes else {
                    eventScanExhausted = true
                    break eventScanLoop
                }
                eventScanEncodedBytes = nextBytes
                previousID = event.id
                scopedEvents.append(event)
            }
            guard page.count == limit else {
                eventScanExhausted = false
                break
            }
            guard let lastID = page.last?.id else {
                eventScanExhausted = false
                break
            }
            eventCursor = lastID
            if pageIndex == Self.maximumEventScanPages - 1 {
                eventScanExhausted = true
            }
        }
        let eventFetchMs = mcNowMillis() - eventFetchStarted
        if eventScanExhausted {
            var summary = SyncIncrementalPullSummary(
                syncType: .eventIncremental,
                eventsFetched: scopedEvents.count,
                watermarkBefore: watermarkBefore,
                watermarkAfter: watermarkBefore
            )
            summary.eventsProcessed = scopedEvents.count
            summary.requiresFullRecoveryReason = "sync_event_scan_page_budget_exceeded"
            summary.eventPageFetchMs = eventFetchMs
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }
        guard !scopedEvents.isEmpty else {
            let scannedWatermark = watermarkBefore
            if let controller, let continuationGeneration {
                return try await verifyStableContinuation(
                    ownerUserID: ownerUserID, modelContainer: modelContainer, scope: scope,
                    watermark: watermarkBefore, controller: controller,
                    generation: continuationGeneration, eventFetchMs: eventFetchMs,
                    totalStarted: totalStarted
                )
            }
            if scannedWatermark > watermarkBefore {
                // This owner page was fully examined for the selected shop. Advance
                // the shop-scoped checkpoint even when every row belongs elsewhere,
                // otherwise the same foreign-shop page is fetched forever.
                try await persistVerifiedWatermarkAdvance(
                    ownerUserID: ownerUserID,
                    scope: scope,
                    watermarkScope: watermarkScope,
                    from: watermarkBefore,
                    through: scannedWatermark
                )
            }
            guard try shouldRunLightReconcile(
                ownerUserID: ownerUserID,
                storeIdentity: watermarkScope.storeIdentity,
                scope: scope,
                force: forceLightReconcile
            ) else {
                var summary = SyncIncrementalPullSummary.noWork(watermark: scannedWatermark)
                summary.watermarkBefore = watermarkBefore
                summary.eventPageFetchMs = eventFetchMs
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            var summary = try await recoverCanonicalDriftIfNeeded(
                ownerUserID: ownerUserID,
                modelContainer: modelContainer,
                isAuthenticated: isAuthenticated,
                watermark: scannedWatermark,
                scope: scope
            )
            try recordLightReconcileCompleted(
                ownerUserID: ownerUserID,
                storeIdentity: watermarkScope.storeIdentity,
                scope: scope
            )
            summary.watermarkBefore = watermarkBefore
            summary.watermarkAfter = scannedWatermark
            summary.eventPageFetchMs = eventFetchMs
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }

        var summary = SyncIncrementalPullSummary(
            syncType: .eventIncremental,
            eventsFetched: scopedEvents.count,
            watermarkBefore: watermarkBefore,
            watermarkAfter: watermarkBefore
        )
        summary.eventPageFetchMs = eventFetchMs

        let sortedEvents = scopedEvents.sorted { $0.id < $1.id }
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let protectedIDs: IncrementalApplyProtectedRemoteIDs
        do {
            protectedIDs = try await protectedRemoteIDs(
                ownerUserID: ownerUserID,
                modelContainer: modelContainer,
                storeIdentity: scope.storeIdentity
            )
        } catch {
            guard let reason = boundedRecoveryReason(for: error) else { throw error }
            summary.requiresFullRecoveryReason = reason
            summary.watermarkAfter = watermarkBefore
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let classification = try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
            scope,
            defaults: defaults
        ) {
            classifyEvents(
                sortedEvents,
                ownerUserID: ownerUserID,
                scopeShopID: scope.shopID,
                protectedIDs: protectedIDs,
                statusStore: statusStore
            )
        }
        let eventsForApply = classification.eventsForApply
        var eventIDs = extractEntityIDs(from: eventsForApply)
        summary.eventsProcessed = sortedEvents.count
        summary.watermarkAfter = checkpointWatermark(
            sortedEvents: sortedEvents,
            watermarkBefore: watermarkBefore,
            firstBlockedEventID: classification.firstBlockedEventID
        )
        summary.requiresFullRecoveryReason = classification.requiresFullRecoveryReason

        // Targeted reads expose current rows, not an as-of-event version. If
        // any event in the ordered page is blocked, publishing an apparently
        // valid prefix could expose state written by a later event for the
        // same entity. Keep the whole page below the durable cursor and hand
        // control to the atomically verified full-recovery generation.
        if let blocked = classification.firstBlockedEventID {
            summary.watermarkAfter = watermarkBefore
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            // Do not publish even a prefix. A blocked echo may instead let the
            // engine replay the original immutable call before a FRESH drain.
            // No such proof exists for ambiguous legacy writes or other domains.
            if let controller, let generation = continuationGeneration,
               classification.requiresFullRecoveryReason == "sync_event_dirty_local",
               !protectedIDs.hasCappedImportMarker,
               let event = sortedEvents.first(where: { $0.id == blocked }), event.domain == "catalog" {
                let ids = entityIDs(for: event)
                if ids.totalIDs == 1, let id = ids.productIDs.first,
                   let changes = protectedIDs.productChanges[id], changes.count == 1,
                   let changeID = changes.first,
                   try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: defaults, operation: {
                       try CatalogPushService.hasReceiptedEdit(changeID: changeID, product: id, scope: scope,
                           context: ModelContext(modelContainer))
                   }) {
                    let deferral = SyncIncrementalLocalWorkDeferral(scope: scope, controller: controller,
                        container: modelContainer, defaults: defaults, generationLease: generation.lease,
                        generationID: generation.generationID, fenceKey: generation.fenceKey,
                        summary: summary, receiptBlocked: true)
                    try await MainActor.run { try deferral.validateForPush() }
                    summary.localWorkDeferral = deferral
                }
            }
            return summary
        }

        if eventIDs.supplierIDs.count > Self.entityIDBudget
            || eventIDs.categoryIDs.count > Self.entityIDBudget
            || eventIDs.productIDs.count > Self.entityIDBudget
            || eventIDs.priceIDs.count > Self.entityIDBudget
            || eventIDs.sessionIDs.count > Self.entityIDBudget {
            // V6 reads are chunked per domain, but an oversized aggregate still
            // exceeds this generation's bounded preflight budget. Do not partially
            // apply the prefix or advance its watermark: request full recovery.
            try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
                scope,
                defaults: defaults
            ) {
                for event in eventsForApply {
                    _ = statusStore.record(
                        event: event,
                        ownerUserID: ownerUserID,
                        scopeShopID: scope.shopID,
                        ids: entityIDs(for: event),
                        status: .blocked,
                        reason: .aggregateEntityIDsTooLarge
                    )
                }
            }
            summary.requiresFullRecoveryReason = "sync_event_aggregate_entity_ids_too_large"
            summary.watermarkAfter = watermarkBefore
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }

        guard eventIDs.hasWork else {
            try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
                scope,
                defaults: defaults
            ) {
                recordApplied(
                    eventsForApply,
                    ownerUserID: ownerUserID,
                    scopeShopID: scope.shopID,
                    statusStore: statusStore
                )
            }
            if summary.watermarkAfter > watermarkBefore {
                do {
                    try await persistVerifiedWatermarkAdvance(
                        ownerUserID: ownerUserID,
                        scope: scope,
                        watermarkScope: watermarkScope,
                        from: watermarkBefore,
                        through: summary.watermarkAfter
                    )
                } catch {
                    guard let reason = boundedRecoveryReason(for: error) else { throw error }
                    summary.requiresFullRecoveryReason = reason
                    summary.watermarkAfter = watermarkBefore
                }
            }
            if !summary.requiresFullRecovery,
               sortedEvents.allSatisfy(isKnownContinuationEvent),
               summary.watermarkAfter == sortedEvents.last?.id,
               let controller, let continuationGeneration {
                return try await verifyStableContinuation(
                    ownerUserID: ownerUserID, modelContainer: modelContainer, scope: scope,
                    watermark: summary.watermarkAfter, controller: controller,
                    generation: continuationGeneration, eventFetchMs: eventFetchMs,
                    totalStarted: totalStarted, classifiedSummary: summary
                )
            }
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }

        guard !eventIDs.hasUnrecoverableGap else {
            summary.requiresFullRecoveryReason = "sync_event_missing_entity_ids"
            summary.watermarkAfter = watermarkBefore
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }

        let productPriceService = ProductPriceIncrementalApplyService(
            remote: remote,
            scope: scope,
            defaults: defaults
        )
        let priceFetchResult: ProductPriceIncrementalFetchResult
        if eventIDs.hasPriceWork {
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            do {
                priceFetchResult = try await productPriceService.fetchTargetedRows(
                    priceIDs: eventIDs.priceIDs,
                    ownerUserID: ownerUserID
                )
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                summary.requiresFullRecoveryReason = reason
                summary.watermarkAfter = watermarkBefore
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            summary.productPriceFetchMs = priceFetchResult.fetchMs
            summary.targetedProductPricesFetched = priceFetchResult.rows.count
            eventIDs.productIDs.formUnion(priceFetchResult.rows.map(\.productID))
        } else {
            priceFetchResult = ProductPriceIncrementalFetchResult()
        }

        let catalogService = CatalogIncrementalApplyService(
            remote: remote,
            scope: scope,
            defaults: defaults
        )
        let catalogFetchResult: CatalogIncrementalFetchResult
        if eventIDs.hasCatalogWork {
            do {
                catalogFetchResult = try await catalogService.fetch(eventIDs: eventIDs)
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                summary.requiresFullRecoveryReason = reason
                summary.watermarkAfter = watermarkBefore
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            summary.targetedSuppliersFetched = catalogFetchResult.suppliers.count
            summary.targetedCategoriesFetched = catalogFetchResult.categories.count
            summary.targetedProductsFetched = catalogFetchResult.products.count
            summary.catalogFetchMs = catalogFetchResult.fetchMs
        } else {
            catalogFetchResult = CatalogIncrementalFetchResult()
        }

        let historyService = HistoryIncrementalApplyService(
            remote: remote,
            scope: scope,
            defaults: defaults
        )
        let historyFetchResult: HistoryIncrementalFetchResult
        if eventIDs.hasHistoryWork {
            do {
                historyFetchResult = try await historyService.fetch(
                    sessionIDs: eventIDs.sessionIDs,
                    ownerUserID: ownerUserID,
                )
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                summary.requiresFullRecoveryReason = reason
                summary.watermarkAfter = watermarkBefore
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            summary.targetedHistoryFetched = historyFetchResult.rows.count
            summary.historyFetchMs = historyFetchResult.fetchMs
        } else {
            historyFetchResult = HistoryIncrementalFetchResult()
        }

        // Every remote row needed by the ordered page is fetched and validated
        // before the first local mutation. If event N cannot be materialized,
        // only the fully preflighted prefix before N may be applied; N and all
        // later events remain invisible and below the durable watermark.
        let dynamicBlock = firstDynamicPreflightBlock(
            events: eventsForApply,
            priceRows: priceFetchResult.rows,
            catalog: catalogFetchResult,
            historyRows: historyFetchResult.rows
        )
        if let dynamicBlock {
            summary.requiresFullRecoveryReason = dynamicBlock.recoveryReason
            summary.watermarkAfter = watermarkBefore
            try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
                scope,
                defaults: defaults
            ) {
                _ = statusStore.record(
                    event: dynamicBlock.event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scope.shopID,
                    ids: entityIDs(for: dynamicBlock.event),
                    status: .blocked,
                    reason: dynamicBlock.statusReason
                )
            }
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }

        // Stabilize the current-row read without assuming a cross-request SQL
        // snapshot. Any mutation visible to the targeted RPC must commit its
        // sync event in the same backend transaction; a tail read performed
        // after all targeted responses therefore detects a newer row version.
        // Discard the page instead of exposing that future state early.
        if let scannedThrough = sortedEvents.last?.id {
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            let stabilityTail: [RemoteSyncEventRow]
            do {
                stabilityTail = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                    try await eventFetcher.fetchSyncEventsAfter(
                        ownerUserID: ownerUserID,
                        afterID: scannedThrough,
                        limit: 1
                    )
                }
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                summary.requiresFullRecoveryReason = reason
                summary.watermarkAfter = watermarkBefore
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            for event in stabilityTail {
                try validateIncrementalReadIdentity(
                    ownerUserID: event.ownerUserID,
                    shopID: event.shopID,
                    scope: scope,
                    remote: eventFetcher
                )
                guard event.id > scannedThrough else {
                    throw ShopSyncRecoveryContractError.nonMonotonicOrDuplicateID
                }
            }
            if !stabilityTail.isEmpty {
                summary.requiresFullRecoveryReason = "sync_event_page_changed_during_targeted_read"
                summary.watermarkAfter = watermarkBefore
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
        }
        let eventsForMutation = eventsForApply
        if !eventsForMutation.isEmpty {
            try await beforeAtomicMutationForTesting?()
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        }
        let atomicResult: SyncEventAtomicMutationResult
        let verifiedScopeKey: String?
        do {
            if let materialFence = eventFetcher as? any ShopScopedMaterialFencePersisting {
                verifiedScopeKey = try await materialFence.verifiedScopeKey(
                    scope: scope, baseline: watermarkBefore, through: summary.watermarkAfter)
            } else {
                verifiedScopeKey = nil
            }
            atomicResult = try await applyMutationPrefixAtomically(
                events: eventsForMutation,
                priceRows: priceFetchResult.rows,
                catalog: catalogFetchResult,
                historyRows: historyFetchResult.rows,
                ownerUserID: ownerUserID,
                modelContainer: modelContainer,
                scope: scope,
                watermarkScope: watermarkScope,
                watermarkBefore: watermarkBefore,
                acceptedWatermark: summary.watermarkAfter,
                verifiedScopeKey: verifiedScopeKey
            )
        } catch {
            guard let reason = boundedRecoveryReason(for: error) else { throw error }
            summary.requiresFullRecoveryReason = reason
            summary.watermarkAfter = watermarkBefore
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }
        try await afterAtomicMutationForTesting?()
        let effectiveBlock = atomicResult.lateProtectedBlock
        let firstBlockedEventID = minEventID(
            classification.firstBlockedEventID,
            effectiveBlock?.event.id
        )
        summary.watermarkAfter = effectiveBlock == nil
            ? checkpointWatermark(
                sortedEvents: sortedEvents,
                watermarkBefore: watermarkBefore,
                firstBlockedEventID: firstBlockedEventID
            )
            : watermarkBefore
        if let effectiveBlock {
            summary.requiresFullRecoveryReason = effectiveBlock.recoveryReason
        }
        summary.productsInserted = atomicResult.catalog.productsInserted
        summary.productsUpdated = atomicResult.catalog.productsUpdated
        summary.productsTombstoned = atomicResult.catalog.productsTombstoned
        summary.suppliersCreated = atomicResult.catalog.suppliersCreated
        summary.suppliersUpdated = atomicResult.catalog.suppliersUpdated
        summary.categoriesCreated = atomicResult.catalog.categoriesCreated
        summary.categoriesUpdated = atomicResult.catalog.categoriesUpdated
        summary.catalogApplyMs = atomicResult.catalogApplyMs
        summary.productPricesInserted = atomicResult.prices.inserted
        summary.productPriceIdentityLinked = atomicResult.prices.remoteIdentityLinked
        summary.productPriceApplyMs = atomicResult.priceApplyMs
        summary.historyInserted = atomicResult.history.insertedCount
        summary.historyUpdated = atomicResult.history.updatedCount
        summary.historyApplyMs = atomicResult.historyApplyMs

        try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
            scope,
            defaults: defaults
        ) {
            if let effectiveBlock {
                _ = statusStore.record(
                    event: effectiveBlock.event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scope.shopID,
                    ids: entityIDs(for: effectiveBlock.event),
                    status: .blocked,
                    reason: effectiveBlock.statusReason
                )
            }
            recordApplied(
                atomicResult.appliedEvents,
                ownerUserID: ownerUserID,
                scopeShopID: scope.shopID,
                statusStore: statusStore
            )
        }
        if summary.watermarkAfter > watermarkBefore {
            do {
                try await persistVerifiedWatermarkAdvance(
                    ownerUserID: ownerUserID,
                    scope: scope,
                    watermarkScope: watermarkScope,
                    from: watermarkBefore,
                    through: summary.watermarkAfter,
                    expectedScopeKey: atomicResult.checkpointCommitted ? verifiedScopeKey : nil
                )
            } catch ShopSyncRecoveryContractError.scopeFenceMissing where atomicResult.checkpointCommitted {
                summary.checkpointPublicationPending = true
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                summary.requiresFullRecoveryReason = reason
                if !atomicResult.checkpointCommitted {
                    summary.watermarkAfter = watermarkBefore
                }
            }
        }
        if !summary.requiresFullRecovery, !summary.checkpointPublicationPending,
           sortedEvents.allSatisfy(isKnownContinuationEvent),
           summary.watermarkAfter == sortedEvents.last?.id,
           summary.eventsProcessed == sortedEvents.count,
           let controller, let continuationGeneration {
            summary.continuationReceipt = try await issueContinuationReceipt(
                summary: summary, controller: controller, container: modelContainer,
                scope: scope, generation: continuationGeneration
            )
        }
        summary.totalElapsedMs = mcNowMillis() - totalStarted
        return summary
    }

    private func captureContinuationGeneration(
        controller: SyncStoreGenerationController?, container: ModelContainer,
        scope: Task126VerifiedOwnerStoreScope, watermark: Int64
    ) async throws -> SyncIncrementalContinuationGeneration? {
        guard let controller, watermark >= 0 else { return nil }
        let dependencies = SyncIncrementalContinuationReadDependencies(
            defaults: defaults, watermarkStore: watermarkStore
        )
        return try await MainActor.run {
            try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: dependencies.defaults) {
                try Task126OwnerStoreGate.validateRegisteredActiveContainerWithLeaseHeld(container)
                guard let lease = controller.captureLease(for: container),
                      let manifest = controller.activeManifest,
                      try controller.isActiveRecoveryFinalized(scope: scope),
                      dependencies.watermarkStore.matchesRecoveryGeneration(
                        manifest.generationID, watermark: watermark,
                        scope: .init(ownerUserID: scope.ownerUserID, storeIdentity: scope.storeIdentity)
                      ),
                      let fenceKey = ShopSyncRecoveryFenceStore(defaults: dependencies.defaults).continuationScopeKey(
                        accountHash: scope.accountHash, storeIdentity: scope.storeIdentity,
                        deviceIdentityHash: scope.deviceIdentityHash, watermark: watermark,
                        generationID: manifest.generationID
                      ) else { return nil }
                return SyncIncrementalContinuationGeneration(
                    lease: lease, generationID: manifest.generationID, fenceKey: fenceKey,
                    checkpoint: manifest.checkpoint, localVerification: manifest.localVerification
                )
            }
        }
    }

    private func issueContinuationReceipt(
        summary: SyncIncrementalPullSummary, controller: SyncStoreGenerationController,
        container: ModelContainer, scope: Task126VerifiedOwnerStoreScope,
        generation: SyncIncrementalContinuationGeneration,
        expectedCounts: SyncInventoryCountSnapshot? = nil
    ) async throws -> SyncIncrementalContinuationReceipt? {
        try Task.checkCancellation()
        guard !summary.requiresFullRecovery, !summary.verifiedConvergence else { return nil }
        let dependencies = SyncIncrementalContinuationReadDependencies(
            defaults: defaults, watermarkStore: watermarkStore
        )
        return try await MainActor.run {
            try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: dependencies.defaults) {
                let counts = try LocalDatabasePublicSummary.makeReconciliationAware(context: ModelContext(container))
                guard expectedCounts == nil || expectedCounts == counts else { return nil }
                let receipt = SyncIncrementalContinuationReceipt(
                    scope: scope, controller: controller, container: container, defaults: dependencies.defaults,
                    generationLease: generation.lease, generationID: generation.generationID,
                    fenceKey: generation.fenceKey, localCounts: counts, summary: summary
                )
                // Counts above and this check share one synchronous MainActor
                // writer lease. Re-enumerating the same history here would
                // compete with the next commit without crossing a lease boundary.
                // Always reject new local work and stale cursor authority.
                do { try receipt.validateScopeAndWorkWithLeaseHeld() }
                catch is CancellationError { throw CancellationError() }
                catch { return nil }
                return receipt
            }
        }
    }

    private func verifyStableContinuation(
        ownerUserID: UUID, modelContainer: ModelContainer, scope: Task126VerifiedOwnerStoreScope,
        watermark: Int64, controller: SyncStoreGenerationController,
        generation: SyncIncrementalContinuationGeneration, eventFetchMs: Int, totalStarted: Int,
        classifiedSummary: SyncIncrementalPullSummary? = nil
    ) async throws -> SyncIncrementalPullSummary {
        let strongVerifier = generation.checkpoint.maxEventID == watermark
            ? eventFetcher as? any ShopScopedIncrementalNoWorkVerifying : nil
        let protectedIDs = try await protectedRemoteIDs(
            ownerUserID: ownerUserID, modelContainer: modelContainer, storeIdentity: scope.storeIdentity
        )
        let localWorkPending = !protectedIDs.suppliers.isEmpty || !protectedIDs.categories.isEmpty
            || !protectedIDs.products.isEmpty || !protectedIDs.prices.isEmpty
            || !protectedIDs.history.isEmpty || !protectedIDs.logicalKeys.isEmpty
            || protectedIDs.hasCappedImportMarker
        var strongLocalCounts: SyncInventoryCountSnapshot?
        if let strongVerifier {
            if !localWorkPending {
                // Retain current-local/count parity for a continuation. Local
                // work keeps its original deferral to push, even if it changes
                // counts; a strong marker still precedes that deferral below.
                let drift = try await fetchCanonicalDrift(modelContainer: modelContainer, scope: scope, recoveryScope: generation.checkpoint.scope)
                guard drift.isAligned else {
                    var summary = classifiedSummary ?? SyncIncrementalPullSummary.noWork(watermark: watermark)
                    summary.requiresFullRecoveryReason = "canonical_drift_detected"
                    summary.eventPageFetchMs = eventFetchMs
                    summary.totalElapsedMs = mcNowMillis() - totalStarted
                    return summary
                }
                strongLocalCounts = drift.local
            }
            // The marker executes the original full checkpoint, including its
            // global preflight. It precedes even a local-work deferral to push.
            // Counts alone cannot detect a same-count material change or a
            // deleted event whose visible head returned to W.
            do {
                try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                    try await strongVerifier.verifyNoWork(ownerUserID: ownerUserID, scope: scope,
                        watermark: watermark, baselineCheckpoint: generation.checkpoint,
                        localVerification: generation.localVerification)
                }
                try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            } catch {
                guard let reason = boundedRecoveryReason(for: error) else { throw error }
                var summary = classifiedSummary ?? SyncIncrementalPullSummary.noWork(watermark: watermark)
                summary.requiresFullRecoveryReason = reason
                summary.eventPageFetchMs = eventFetchMs
                summary.totalElapsedMs = mcNowMillis() - totalStarted
                return summary
            }
        }
        // Legacy adapters and W beyond manifest C retain their original
        // counts/tail path; that detector is not a new strong material proof.
        guard !localWorkPending else {
            var summary = classifiedSummary ?? SyncIncrementalPullSummary.noWork(watermark: watermark)
            summary.requiresFullRecoveryReason = "ordinary_continuation_local_work_pending"
            if !protectedIDs.hasCappedImportMarker {
                let deferral = SyncIncrementalLocalWorkDeferral(scope: scope, controller: controller,
                    container: modelContainer, defaults: defaults, generationLease: generation.lease,
                    generationID: generation.generationID, fenceKey: generation.fenceKey, summary: summary)
                try await MainActor.run { try deferral.validateForPush() }
                summary.localWorkDeferral = deferral
            }
            return summary
        }
        if strongVerifier != nil {
            var summary = classifiedSummary ?? SyncIncrementalPullSummary(
                syncType: .lightReconcile, watermarkBefore: watermark, watermarkAfter: watermark)
            summary.continuationReceipt = try await issueContinuationReceipt(summary: summary,
                controller: controller, container: modelContainer, scope: scope, generation: generation,
                expectedCounts: strongLocalCounts)
            try recordLightReconcileCompleted(ownerUserID: ownerUserID,
                storeIdentity: scope.storeIdentity, scope: scope)
            summary.eventPageFetchMs = eventFetchMs
            summary.totalElapsedMs = mcNowMillis() - totalStarted
            return summary
        }
        let drift = try await fetchCanonicalDrift(modelContainer: modelContainer, scope: scope, recoveryScope: generation.checkpoint.scope)
        var summary = classifiedSummary ?? SyncIncrementalPullSummary(
            syncType: .lightReconcile, watermarkBefore: watermark, watermarkAfter: watermark
        )
        if !drift.isAligned {
            summary.requiresFullRecoveryReason = "canonical_drift_detected"
        }
        if !summary.requiresFullRecovery {
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            let tail = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await eventFetcher.fetchSyncEventsAfter(ownerUserID: ownerUserID, afterID: watermark, limit: 1)
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            guard tail.count <= 1 else { throw ShopSyncRecoveryContractError.invalidPage(domain: .products) }
            for event in tail {
                try validateIncrementalReadIdentity(ownerUserID: event.ownerUserID, shopID: event.shopID,
                                                    scope: scope, remote: eventFetcher)
                guard event.id > watermark else { throw ShopSyncRecoveryContractError.nonMonotonicOrDuplicateID }
            }
            if !tail.isEmpty {
                summary.requiresFullRecoveryReason = "sync_event_page_changed_during_light_reconcile"
            } else {
                summary.continuationReceipt = try await issueContinuationReceipt(
                    summary: summary, controller: controller, container: modelContainer,
                    scope: scope, generation: generation, expectedCounts: drift.local
                )
            }
        }
        try recordLightReconcileCompleted(ownerUserID: ownerUserID,
            storeIdentity: scope.storeIdentity, scope: scope)
        summary.eventPageFetchMs = eventFetchMs
        summary.totalElapsedMs = mcNowMillis() - totalStarted
        return summary
    }

    private func isKnownContinuationEvent(_ event: RemoteSyncEventRow) -> Bool {
        switch (event.domain, event.eventType) {
        case ("catalog", "catalog_changed"), ("catalog", "catalog_tombstone"),
             ("prices", "prices_changed"),
             ("history", "history_changed"), ("history", "history_tombstone"):
            return true
        default:
            return false
        }
    }

    /// Commits the durable V6 opaque scope fence before exposing a newer
    /// watermark. A crash or lease change between the two writes leaves an
    /// intentionally unusable fence/watermark combination that requests full
    /// recovery, never a mixed-scope incremental read.
    private func persistVerifiedWatermarkAdvance(
        ownerUserID: UUID,
        scope: Task126VerifiedOwnerStoreScope,
        watermarkScope: WatermarkStore.Scope,
        from watermark: Int64,
        through newWatermark: Int64,
        expectedScopeKey: String? = nil
    ) async throws {
        guard newWatermark > watermark else { return }
        if let materialFence = eventFetcher as? any ShopScopedMaterialFencePersisting,
           let expectedScopeKey {
            try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await materialFence.advanceDurableFence(ownerUserID: ownerUserID, scope: scope,
                    from: watermark, through: newWatermark, expectedScopeKey: expectedScopeKey)
            }
        } else if let fencePersisting = eventFetcher as? any ShopScopedIncrementalFencePersisting {
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
            try await Task126OwnerStoreGate.withAutomaticScope(scope) {
                try await fencePersisting.advanceDurableFence(
                    ownerUserID: ownerUserID,
                    scope: scope,
                    from: watermark,
                    through: newWatermark
                )
            }
            try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        } else if let authorizing = eventFetcher as? any ShopScopedIncrementalRPCAuthorizing,
                  authorizing.usesServerAuthorizedShopScope {
            // A server-authorized V6 reader without the matching durable
            // fence writer is not a compatible implementation. Do not let it
            // silently advance into the next request without scope proof.
            throw ShopSyncRecoveryContractError.scopeFenceMissing
        }
        try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
            scope,
            defaults: defaults
        ) {
            let current = watermarkStore.watermark(for: watermarkScope)
            guard current == watermark || current == newWatermark else {
                throw ShopSyncRecoveryContractError.scopeFenceMissing
            }
            watermarkStore.save(newWatermark, for: watermarkScope)
            guard watermarkStore.watermark(for: watermarkScope) == newWatermark else {
                throw ShopSyncRecoveryContractError.scopeFenceMissing
            }
        }
    }

    private func boundedRecoveryReason(for error: Error) -> String? {
        guard let contractError = error as? ShopSyncRecoveryContractError else {
            return nil
        }
        switch contractError {
        case .fullRecoveryRequired:
            return "sync_event_backend_requires_full_recovery"
        case .scopeFenceMissing:
            return "sync_event_scope_fence_missing"
        case .markerNotVerified:
            return "sync_event_marker_not_verified"
        case .invalidCursor:
            return "sync_event_invalid_cursor"
        case let .pageBudgetExceeded(domain):
            return "sync_event_\(domain.rawValue)_page_budget_exceeded"
        case let .resourceBudgetExceeded(domain):
            return "sync_event_\(domain.rawValue)_resource_budget_exceeded"
        case .totalResourceBudgetExceeded:
            return "sync_event_total_resource_budget_exceeded"
        default:
            return nil
        }
    }

    private func applyMutationPrefixAtomically(
        events: [RemoteSyncEventRow],
        priceRows: [RemoteInventoryProductPriceRow],
        catalog: CatalogIncrementalFetchResult,
        historyRows: [RemoteSharedSheetSessionRow],
        ownerUserID: UUID,
        modelContainer: ModelContainer,
        scope: Task126VerifiedOwnerStoreScope,
        watermarkScope: WatermarkStore.Scope,
        watermarkBefore: Int64,
        acceptedWatermark: Int64,
        verifiedScopeKey: String?
    ) async throws -> SyncEventAtomicMutationResult {
        let candidates = events.sorted(by: { $0.id < $1.id }).map {
            SyncEventMutationCandidate(event: $0, ids: entityIDs(for: $0))
        }
        let defaults = defaults
        let watermarkStore = watermarkStore
        let atomicMutationProbeForTesting = atomicMutationProbeForTesting
        #if DEBUG
        // Detached SwiftData work does not inherit task-local correlation.
        let b6Cycle = PilotCommitTrace.B6Context.cycle
        #endif
        return try await Task.detached(priority: .userInitiated) {
            var forcedHistoryBlock: RemoteSyncEventRow?
            for attempt in 0..<2 {
                let context = ModelContext(modelContainer)
                context.autosaveEnabled = false
                var completed = SyncEventAtomicMutationResult()
                do {
                    try Task126OwnerStoreGate.revalidateAutomaticScope(
                        scope,
                        defaults: defaults
                    )
                    try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
                        scope,
                        defaults: defaults
                    ) {
                        try Task126OwnerStoreGate.validateLocalMutationContainerWithLeaseHeld(
                            modelContainer
                        )
                        guard watermarkStore.watermark(for: watermarkScope) == watermarkBefore else {
                            throw ShopSyncRecoveryContractError.scopeFenceMissing
                        }
                        #if DEBUG
                        let b6Apply = PilotCommitTrace.b6BeginApply(cycle: b6Cycle,
                            productIDs: b6Cycle == nil ? [] : Set(candidates.flatMap { $0.ids.productIDs }),
                            priceIDs: b6Cycle == nil ? [] : Set(candidates.flatMap { $0.ids.priceIDs }),
                            catalogProducts: b6Cycle == nil ? [] : catalog.products,
                            prices: b6Cycle == nil ? [] : priceRows,
                            historyIDs: b6Cycle == nil ? [] : Set(candidates.flatMap { $0.ids.sessionIDs }))
                        var b6Returned = false
                        defer {
                            if !b6Returned { PilotCommitTrace.b6ApplyEnd(b6Apply, returned: false,
                                ns: PilotCommitTrace.b6Now()) }
                        }
                        #endif
                        try context.transaction {
                            // SwiftData can retain an unsaved child and parent after
                            // rolling back their inverse relationship. Detach only
                            // this attempt's insertions before the automatic rollback.
                            var prepared = false
                            defer {
                                if !prepared {
                                    for case let price as ProductPrice in context.insertedModelsArray {
                                        price.product?.priceHistory.removeAll { $0 === price }
                                    }
                                    context.rollback()
                                }
                            }
                            let protected = try pendingRemoteIDs(
                                context: context,
                                ownerUserID: ownerUserID,
                                storeIdentity: scope.storeIdentity
                            )
                            var localCatalogIdentityIndex = try IncrementalLocalCatalogIdentityIndex(
                                context: context,
                                includeSuppliers: !catalog.suppliers.isEmpty,
                                includeCategories: !catalog.categories.isEmpty,
                                includeProducts: !catalog.products.isEmpty
                                    || !catalog.suppliers.isEmpty
                                    || !catalog.categories.isEmpty
                            )
                            #if DEBUG
                            // Existing identity index only: no observer database read.
                            let b6BeforeBody = b6Apply.flatMap { ticket in
                                let matches = localCatalogIdentityIndex.products(remoteID: ticket.targetID)
                                return matches.count == 1 ? PilotCommitTrace.b6ProductBody(matches[0]) : nil
                            }
                            let b6BeforeWasLive = b6Apply.map { ticket in
                                let matches = localCatalogIdentityIndex.products(remoteID: ticket.targetID)
                                return matches.count == 1 && matches[0].remoteDeletedAt == nil
                            } ?? false
                            #endif
                            let localPriceIdentityIndex = try IncrementalLocalProductPriceIdentityIndex(
                                context: context,
                                includePrices: !priceRows.isEmpty
                                    || catalog.products.contains(where: { $0.deletedAt != nil })
                            )
                            let localHistoryIdentityIndex: IncrementalLocalHistoryIdentityIndex?
                            if candidates.contains(where: { $0.event.domain == "history" }) {
                                let eligibleHistory = try HistoryIncrementalApplyService
                                    .localEntriesEligibleForIncrementalApply(
                                        historyRows,
                                        ownerUserID: ownerUserID,
                                        context: context,
                                        scope: scope
                                    )
                                localHistoryIdentityIndex = try IncrementalLocalHistoryIdentityIndex(
                                    entries: eligibleHistory
                                )
                            } else {
                                localHistoryIdentityIndex = nil
                            }
                            let pendingBlock = firstLateProtectedCandidate(
                                candidates,
                                protected: protected,
                                catalog: catalog,
                                priceRows: priceRows,
                                catalogIdentityIndex: localCatalogIdentityIndex,
                                priceIdentityIndex: localPriceIdentityIndex
                            ).map {
                                SyncEventDynamicPreflightBlock(
                                    event: $0.event,
                                    recoveryReason: "sync_event_dirty_local",
                                    statusReason: .dirtyLocal
                                )
                            }
                            let materializationBlock = try firstLateMaterializationConflictCandidate(
                                candidates,
                                catalog: catalog,
                                priceRows: priceRows,
                                historyRows: historyRows,
                                catalogIdentityIndex: localCatalogIdentityIndex,
                                priceIdentityIndex: localPriceIdentityIndex,
                                historyIdentityIndex: localHistoryIdentityIndex
                            ).map {
                                SyncEventDynamicPreflightBlock(
                                    event: $0.event,
                                    recoveryReason: "sync_event_remote_row_not_materializable",
                                    statusReason: .remoteRowNotMaterializable
                                )
                            }
                            let forcedBlock = forcedHistoryBlock.map {
                                SyncEventDynamicPreflightBlock(
                                    event: $0,
                                    recoveryReason: "sync_event_dirty_local",
                                    statusReason: .dirtyLocal
                                )
                            }
                            let lateBlock = [pendingBlock, materializationBlock, forcedBlock]
                                .compactMap { $0 }
                                .min(by: { $0.event.id < $1.event.id })
                            // Like the remote preflight, a late local blocker
                            // invalidates the entire current-state page. No
                            // prefix is safe to expose without versioned/as-of
                            // targeted reads.
                            let applied = lateBlock == nil ? candidates : []
                            var ids = mutationEntityIDs(from: applied)
                            let selectedPrices = priceRows.filter {
                                ids.priceIDs.contains($0.id)
                            }
                            ids.productIDs.formUnion(selectedPrices.map(\.productID))
                            let selectedCatalog = try catalogIncrementalMutationRows(
                                fetched: catalog,
                                eventIDs: ids
                            )
                            let selectedHistory = historyRows.filter {
                                ids.sessionIDs.contains($0.remoteID)
                            }
                            guard ids.sessionIDs.isSubset(
                                of: Set(selectedHistory.map(\.remoteID))
                            ) else {
                                throw SyncEventIncrementalApplyError.dynamicPreflightRequired
                            }

                            let catalogStarted = mcNowMillis()
                            let catalogResult = try applyTargetedCatalogMutationRows(
                                selectedCatalog,
                                protected: protected,
                                context: context,
                                localIdentityIndex: &localCatalogIdentityIndex
                            )
                            let catalogApplyMs = mcNowMillis() - catalogStarted
                            for row in selectedCatalog.suppliers where !protected.suppliers.contains(row.id) {
                                try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
                            }
                            for row in selectedCatalog.categories where !protected.categories.contains(row.id) {
                                try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
                            }
                            for row in selectedCatalog.products where !protected.products.contains(row.id) {
                                try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
                            }
                            try atomicMutationProbeForTesting?(.afterCatalog)

                            let priceStarted = mcNowMillis()
                            #if DEBUG
                            let priceResult = try PilotCommitTrace.B6Context.$apply.withValue(b6Apply) {
                                try applyTargetedProductPriceMutationRows(selectedPrices,
                                    protected: protected, context: context)
                            }
                            #else
                            let priceResult = try applyTargetedProductPriceMutationRows(
                                selectedPrices,
                                protected: protected,
                                context: context
                            )
                            #endif
                            for row in selectedPrices {
                                try LocalCatalogBodyProofStore.record(row, context: context, scope: scope)
                            }
                            let priceApplyMs = mcNowMillis() - priceStarted
                            try atomicMutationProbeForTesting?(.afterPrices)

                            let historyStarted = mcNowMillis()
                            #if DEBUG
                            let historyResult = try PilotCommitTrace.B6Context.$apply.withValue(b6Apply) {
                                try HistoryIncrementalApplyService.applyRemoteSharedSheetSessions(
                                    selectedHistory, ownerUserID: ownerUserID, context: context, scope: scope)
                            }
                            #else
                            let historyResult = try HistoryIncrementalApplyService
                                .applyRemoteSharedSheetSessions(
                                    selectedHistory,
                                    ownerUserID: ownerUserID,
                                    context: context,
                                    scope: scope
                                )
                            #endif
                            guard historyResult.skippedDirtyRemoteIDs.isEmpty else {
                                throw SyncEventLateDirtyHistoryError(
                                    remoteIDs: historyResult.skippedDirtyRemoteIDs
                                )
                            }
                            let historyApplyMs = mcNowMillis() - historyStarted
                            try atomicMutationProbeForTesting?(.afterHistory)
                            // A refresh of a technical row proof alone does
                            // not turn a body-identical replay into a material batch.
                            let checkpointCommitted = context.insertedModelsArray.contains { !($0 is SyncEventOutboxEntry) }
                                || context.changedModelsArray.contains { !($0 is SyncEventOutboxEntry) }
                                || context.deletedModelsArray.contains { !($0 is SyncEventOutboxEntry) }
                            if checkpointCommitted {
                                try WatermarkStore.MaterialCheckpoint.stage(
                                    from: watermarkBefore, through: acceptedWatermark,
                                    verifiedScopeKey: verifiedScopeKey,
                                    in: context, scope: scope
                                )
                            }
                            if context.hasChanges {
                                try Task126OwnerStoreGate.markDurableProofDirtyWithLeaseHeld(modelContainer)
                            }
                            // ModelContext.transaction owns the only durable commit.
                            // Calling save() here would publish the three domains
                            // before a later error could roll the transaction back.
                            try atomicMutationProbeForTesting?(.afterMutationsBeforeCommit)
                            #if DEBUG
                            if let ticket = b6Apply {
                                let matches = localCatalogIdentityIndex.products(remoteID: ticket.targetID)
                                let remoteRows = selectedCatalog.products.filter { $0.id == ticket.targetID }
                                if matches.count == 1, remoteRows.count == 1 {
                                    if remoteRows[0].deletedAt == nil {
                                        PilotCommitTrace.b6MappedProduct(ticket, beforeBody: b6BeforeBody,
                                            product: matches[0], rawVersion: remoteRows[0].updatedAt)
                                    } else {
                                        PilotCommitTrace.b6MappedDeletion(ticket, beforeBody: b6BeforeBody,
                                            beforeWasLive: b6BeforeWasLive, product: matches[0], row: remoteRows[0])
                                    }
                                }
                            }
                            #endif
                            completed = SyncEventAtomicMutationResult(
                                appliedEvents: applied.map(\.event),
                                lateProtectedBlock: lateBlock,
                                checkpointCommitted: checkpointCommitted,
                                catalog: catalogResult,
                                prices: priceResult,
                                history: historyResult,
                                catalogApplyMs: catalogApplyMs,
                                priceApplyMs: priceApplyMs,
                                historyApplyMs: historyApplyMs
                            )
                            prepared = true
                        }
                        #if DEBUG
                        let b6CommitReturnNS = PilotCommitTrace.b6Now()
                        b6Returned = true
                        PilotCommitTrace.b6ApplyEnd(b6Apply, returned: true, ns: b6CommitReturnNS)
                        #endif
                        Task126OwnerStoreGate.finishAcceptedLocalWriteWithLeaseHeld(modelContainer, ownerUserID: ownerUserID)
                    }
                    return completed
                } catch let error as SyncEventLateDirtyHistoryError {
                    guard attempt == 0,
                          let event = candidates.first(where: {
                              !$0.ids.sessionIDs.isDisjoint(with: error.remoteIDs)
                          })?.event else {
                        throw SyncEventIncrementalApplyError.dynamicPreflightRequired
                    }
                    forcedHistoryBlock = event
                }
            }
            throw SyncEventIncrementalApplyError.dynamicPreflightRequired
        }.value
    }

    private func mutationEntityIDs(
        from candidates: [SyncEventMutationCandidate]
    ) -> SyncEventEntityIDSet {
        candidates.reduce(into: SyncEventEntityIDSet()) { result, candidate in
            switch candidate.event.domain {
            case "catalog":
                result.supplierIDs.formUnion(candidate.ids.supplierIDs)
                result.categoryIDs.formUnion(candidate.ids.categoryIDs)
                result.productIDs.formUnion(candidate.ids.productIDs)
            case "prices":
                result.priceIDs.formUnion(candidate.ids.priceIDs)
                result.productIDs.formUnion(candidate.ids.productIDs)
            case "history":
                result.sessionIDs.formUnion(candidate.ids.sessionIDs)
            default:
                break
            }
        }
    }

    private func firstLateProtectedCandidate(
        _ candidates: [SyncEventMutationCandidate],
        protected: IncrementalApplyProtectedRemoteIDs,
        catalog: CatalogIncrementalFetchResult,
        priceRows: [RemoteInventoryProductPriceRow],
        catalogIdentityIndex: IncrementalLocalCatalogIdentityIndex,
        priceIdentityIndex: IncrementalLocalProductPriceIdentityIndex
    ) -> SyncEventMutationCandidate? {
        if protected.hasCappedImportMarker {
            return candidates.min(by: { $0.event.id < $1.event.id })
        }
        let productRows = Dictionary(
            catalog.products.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let supplierRows = Dictionary(
            catalog.suppliers.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let categoryRows = Dictionary(
            catalog.categories.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let pricesByID = Dictionary(
            priceRows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        return candidates.sorted(by: { $0.event.id < $1.event.id }).first { candidate in
            if containsProtectedIDs(candidate.ids, protectedIDs: protected) {
                return true
            }

            for supplierID in candidate.ids.supplierIDs {
                if let row = supplierRows[supplierID],
                   row.deletedAt == nil,
                   protected.logicalKeys.contains(LocalPendingChangeLogicalKey.supplier(
                       remoteID: nil,
                       name: row.name
                   )) {
                    return true
                }
                if supplierRows[supplierID]?.deletedAt != nil,
                   catalogIdentityIndex.products(supplierRemoteID: supplierID).contains(where: {
                       isProtectedProduct($0, protected: protected)
                   }) {
                    return true
                }
            }
            for categoryID in candidate.ids.categoryIDs {
                if let row = categoryRows[categoryID],
                   row.deletedAt == nil,
                   protected.logicalKeys.contains(LocalPendingChangeLogicalKey.category(
                       remoteID: nil,
                       name: row.name
                   )) {
                    return true
                }
                if categoryRows[categoryID]?.deletedAt != nil,
                   catalogIdentityIndex.products(categoryRemoteID: categoryID).contains(where: {
                       isProtectedProduct($0, protected: protected)
                   }) {
                    return true
                }
            }

            var productIDs = candidate.ids.productIDs
            for priceID in candidate.ids.priceIDs {
                if let price = pricesByID[priceID] {
                    productIDs.insert(price.productID)
                }
            }
            for productID in productIDs {
                guard let row = productRows[productID] else { continue }
                if row.deletedAt == nil {
                    if protected.logicalKeys.contains(LocalPendingChangeLogicalKey.product(
                       remoteID: nil,
                       barcode: row.barcode
                    )) {
                        return true
                    }
                    if row.supplierID.map(protected.suppliers.contains) == true
                        || row.categoryID.map(protected.categories.contains) == true {
                        return true
                    }
                    if let supplierID = row.supplierID,
                       let supplier = supplierRows[supplierID],
                       protected.logicalKeys.contains(LocalPendingChangeLogicalKey.supplier(
                           remoteID: nil,
                           name: supplier.name
                       )) {
                        return true
                    }
                    if let categoryID = row.categoryID,
                       let category = categoryRows[categoryID],
                       protected.logicalKeys.contains(LocalPendingChangeLogicalKey.category(
                           remoteID: nil,
                           name: category.name
                       )) {
                        return true
                    }
                }
                if row.deletedAt != nil,
                   catalogIdentityIndex.products(remoteID: productID).contains(where: {
                    hasProtectedPrice(
                        for: $0,
                        protected: protected,
                        priceIdentityIndex: priceIdentityIndex
                    )
                }) {
                    return true
                }
            }
            for priceID in candidate.ids.priceIDs {
                guard let row = pricesByID[priceID],
                      let normalizedType = SupabasePullPreviewNormalizer.normalizedPriceType(row.type),
                      let effectiveAt = ProductPriceEffectiveAtCanonicalizer.canonicalDate(
                          from: row.effectiveAt
                      ),
                      let product = productRows[row.productID] else {
                    continue
                }
                let type = priceType(from: normalizedType)
                if protected.logicalKeys.contains(LocalPendingChangeLogicalKey.productPrice(
                    productRemoteID: row.productID,
                    productBarcode: product.barcode,
                    type: type,
                    effectiveAt: effectiveAt
                )) || protected.logicalKeys.contains(LocalPendingChangeLogicalKey.productPrice(
                    productRemoteID: nil,
                    productBarcode: product.barcode,
                    type: type,
                    effectiveAt: effectiveAt
                )) {
                    return true
                }
            }
            for sessionID in candidate.ids.sessionIDs {
                if protected.logicalKeys.contains(LocalPendingChangeLogicalKey.remoteEntity(
                    kind: .historySession,
                    remoteID: sessionID
                )) {
                    return true
                }
            }
            return false
        }
    }

    private func isProtectedProduct(
        _ product: Product,
        protected: IncrementalApplyProtectedRemoteIDs
    ) -> Bool {
        if product.remoteID.map(protected.products.contains) == true {
            return true
        }
        return protected.logicalKeys.contains(LocalPendingChangeLogicalKey.product(
            remoteID: nil,
            barcode: product.barcode
        ))
    }

    private func hasProtectedPrice(
        for product: Product,
        protected: IncrementalApplyProtectedRemoteIDs,
        priceIdentityIndex: IncrementalLocalProductPriceIdentityIndex
    ) -> Bool {
        priceIdentityIndex.prices(product: product).contains { price in
            if price.remoteID.map(protected.prices.contains) == true {
                return true
            }
            return protected.logicalKeys.contains(LocalPendingChangeLogicalKey.productPrice(
                productRemoteID: product.remoteID,
                productBarcode: product.barcode,
                type: price.type,
                effectiveAt: price.effectiveAt
            )) || protected.logicalKeys.contains(LocalPendingChangeLogicalKey.productPrice(
                productRemoteID: nil,
                productBarcode: product.barcode,
                type: price.type,
                effectiveAt: price.effectiveAt
            ))
        }
    }

    private func firstLateMaterializationConflictCandidate(
        _ candidates: [SyncEventMutationCandidate],
        catalog: CatalogIncrementalFetchResult,
        priceRows: [RemoteInventoryProductPriceRow],
        historyRows: [RemoteSharedSheetSessionRow],
        catalogIdentityIndex: IncrementalLocalCatalogIdentityIndex,
        priceIdentityIndex: IncrementalLocalProductPriceIdentityIndex,
        historyIdentityIndex: IncrementalLocalHistoryIdentityIndex?
    ) throws -> SyncEventMutationCandidate? {
        let pricesByID = Dictionary(
            priceRows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let historyByID = Dictionary(
            historyRows.map { ($0.remoteID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var claimedHistoryEntries: [ObjectIdentifier: UUID] = [:]
        for candidate in candidates.sorted(by: { $0.event.id < $1.event.id }) {
            var ids = mutationEntityIDs(from: [candidate])
            let selectedPrices = candidate.ids.priceIDs.compactMap { pricesByID[$0] }
            ids.productIDs.formUnion(selectedPrices.map(\.productID))
            let rows = try catalogIncrementalMutationRows(fetched: catalog, eventIDs: ids)
            if rows.suppliers.contains(where: {
                hasLocalSupplierIdentityConflict($0, index: catalogIdentityIndex)
            }) || rows.categories.contains(where: {
                hasLocalCategoryIdentityConflict($0, index: catalogIdentityIndex)
            }) || rows.products.contains(where: {
                hasLocalProductIdentityConflict($0, index: catalogIdentityIndex)
            }) {
                return candidate
            }
            for price in selectedPrices {
                guard let productRow = catalog.products.first(where: {
                    $0.id == price.productID
                }), !hasLocalProductPriceConflict(
                    price,
                    productRow: productRow,
                    catalogIdentityIndex: catalogIdentityIndex,
                    priceIdentityIndex: priceIdentityIndex
                ) else {
                    return candidate
                }
            }
            for sessionID in candidate.ids.sessionIDs {
                guard let row = historyByID[sessionID],
                      let historyIdentityIndex,
                      !historyIdentityIndex.hasConflict(with: row) else {
                    return candidate
                }
                if let objectID = historyIdentityIndex.resolvedObjectIdentifier(for: row) {
                    if let priorRemoteID = claimedHistoryEntries[objectID],
                       priorRemoteID != row.remoteID {
                        return candidate
                    }
                    claimedHistoryEntries[objectID] = row.remoteID
                }
            }
        }
        return nil
    }

    private func hasLocalSupplierIdentityConflict(
        _ row: RemoteInventorySupplierRow,
        index: IncrementalLocalCatalogIdentityIndex
    ) -> Bool {
        let byRemoteID = index.suppliers(remoteID: row.id)
        guard byRemoteID.count <= 1 else { return true }
        guard row.deletedAt == nil,
              let name = SupabasePullPreviewNormalizer.normalizedLookupName(row.name) else {
            return false
        }
        let byName = index.suppliers(canonicalName: name)
        guard byName.count <= 1 else { return true }
        if let remote = byRemoteID.first, let named = byName.first, remote !== named {
            return true
        }
        return byName.first.flatMap(\.remoteID).map { $0 != row.id } ?? false
    }

    private func hasLocalCategoryIdentityConflict(
        _ row: RemoteInventoryCategoryRow,
        index: IncrementalLocalCatalogIdentityIndex
    ) -> Bool {
        let byRemoteID = index.categories(remoteID: row.id)
        guard byRemoteID.count <= 1 else { return true }
        guard row.deletedAt == nil,
              let name = SupabasePullPreviewNormalizer.normalizedLookupName(row.name) else {
            return false
        }
        let byName = index.categories(canonicalName: name)
        guard byName.count <= 1 else { return true }
        if let remote = byRemoteID.first, let named = byName.first, remote !== named {
            return true
        }
        return byName.first.flatMap(\.remoteID).map { $0 != row.id } ?? false
    }

    private func hasLocalProductIdentityConflict(
        _ row: RemoteInventoryProductRow,
        index: IncrementalLocalCatalogIdentityIndex
    ) -> Bool {
        let byRemoteID = index.products(remoteID: row.id)
        guard byRemoteID.count <= 1 else { return true }
        guard row.deletedAt == nil,
              let barcode = SupabasePullPreviewNormalizer.normalizedBarcode(row.barcode) else {
            return false
        }
        let byBarcode = index.products(canonicalBarcode: barcode)
        guard byBarcode.count <= 1 else { return true }
        if let remote = byRemoteID.first, let keyed = byBarcode.first, remote !== keyed {
            return true
        }
        return byBarcode.first.flatMap(\.remoteID).map { $0 != row.id } ?? false
    }

    private func hasLocalProductPriceConflict(
        _ row: RemoteInventoryProductPriceRow,
        productRow: RemoteInventoryProductRow,
        catalogIdentityIndex: IncrementalLocalCatalogIdentityIndex,
        priceIdentityIndex: IncrementalLocalProductPriceIdentityIndex
    ) -> Bool {
        guard let normalizedType = SupabasePullPreviewNormalizer.normalizedPriceType(row.type),
              let effectiveAt = ProductPriceEffectiveAtCanonicalizer.canonicalDate(
                  from: row.effectiveAt
              ),
              let canonicalAmount = PriceCanonicalizer.canonicalAmount(from: row.price) else {
            return true
        }
        let productByRemoteID = catalogIdentityIndex.products(remoteID: row.productID)
        guard let canonicalBarcode = SupabasePullPreviewNormalizer.normalizedBarcode(
            productRow.barcode
        ) else {
            return true
        }
        let productByBarcode = catalogIdentityIndex.products(
            canonicalBarcode: canonicalBarcode
        )
        guard productByRemoteID.count <= 1, productByBarcode.count <= 1 else { return true }
        if let remote = productByRemoteID.first,
           let keyed = productByBarcode.first,
           remote !== keyed {
            return true
        }
        if let keyed = productByBarcode.first,
           let existingRemoteID = keyed.remoteID,
           existingRemoteID != row.productID {
            return true
        }
        let targetProduct = productByRemoteID.first ?? productByBarcode.first
        let remoteMatches = priceIdentityIndex.prices(remoteID: row.id)
        guard remoteMatches.count <= 1 else { return true }
        guard let targetProduct else { return !remoteMatches.isEmpty }
        if let remotePrice = remoteMatches.first, remotePrice.product !== targetProduct {
            return true
        }
        let effectiveKey = ProductPriceEffectiveAtCanonicalizer.canonicalString(from: effectiveAt)
        let logicalMatches = priceIdentityIndex.prices(
            product: targetProduct,
            type: normalizedType,
            effectiveAt: effectiveKey
        )
        if let remotePrice = remoteMatches.first {
            return logicalMatches.contains { $0 !== remotePrice }
        }
        guard logicalMatches.count <= 1 else { return true }
        guard let local = logicalMatches.first else { return false }
        return local.remoteID != nil
            || PriceCanonicalizer.canonicalAmount(from: local.price) != canonicalAmount
    }

    private func recoverCanonicalDriftIfNeeded(
        ownerUserID: UUID,
        modelContainer: ModelContainer,
        isAuthenticated: Bool,
        watermark: Int64,
        scope: Task126VerifiedOwnerStoreScope
    ) async throws -> SyncIncrementalPullSummary {
        let drift = try await fetchCanonicalDrift(modelContainer: modelContainer, scope: scope)
        guard !drift.isAligned else {
            return SyncIncrementalPullSummary(
                syncType: .lightReconcile,
                watermarkBefore: watermark,
                watermarkAfter: watermark
            )
        }

        var summary = SyncIncrementalPullSummary(
            syncType: .lightReconcile,
            watermarkBefore: watermark,
            watermarkAfter: watermark
        )
        summary.requiresFullRecoveryReason = "canonical_drift_detected"
        return summary
    }

    private func fetchCanonicalDrift(
        modelContainer: ModelContainer, scope: Task126VerifiedOwnerStoreScope,
        recoveryScope: ShopSyncRecoveryScope? = nil
    ) async throws -> SyncCountDriftReport {
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let remoteCounts = try await Task126OwnerStoreGate.withAutomaticScope(scope) {
            if let recoveryScope, let scopedRemote = remote as? any ShopScopedReconciliationRemoteCountFetching {
                return try await scopedRemote.fetchReconciliationRemoteCounts(
                    scope: scope, recoveryScope: recoveryScope, defaults: defaults)
            }
            return try await remote.fetchReconciliationRemoteCounts()
        }
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let localCounts = try await Task.detached(priority: .utility) {
            let context = ModelContext(modelContainer)
            return try LocalDatabasePublicSummary.makeReconciliationAware(context: context)
        }.value
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let drift = SyncCountDriftReport.compare(local: localCounts, remote: remoteCounts)
        recordCanonicalDriftDiagnostics(drift)
        return drift
    }

    private func recordCanonicalDriftDiagnostics(_ drift: SyncCountDriftReport) {
        #if DEBUG
        defaults.set(drift.local.products, forKey: "sync.runtime.reconcile.local.products")
        defaults.set(drift.local.suppliers, forKey: "sync.runtime.reconcile.local.suppliers")
        defaults.set(drift.local.categories, forKey: "sync.runtime.reconcile.local.categories")
        defaults.set(drift.local.productPrices, forKey: "sync.runtime.reconcile.local.productPrices")
        defaults.set(drift.local.historySessions, forKey: "sync.runtime.reconcile.local.historySessions")
        defaults.set(drift.remote.products, forKey: "sync.runtime.reconcile.remote.products")
        defaults.set(drift.remote.suppliers, forKey: "sync.runtime.reconcile.remote.suppliers")
        defaults.set(drift.remote.categories, forKey: "sync.runtime.reconcile.remote.categories")
        defaults.set(drift.remote.productPrices, forKey: "sync.runtime.reconcile.remote.productPrices")
        defaults.set(drift.remote.historySessions, forKey: "sync.runtime.reconcile.remote.historySessions")
        defaults.set(
            drift.mismatches.map(\.rawValue).joined(separator: ","),
            forKey: "sync.runtime.reconcile.mismatches"
        )
        #endif
    }

    private func watermarkKey(ownerUserID: UUID) -> String {
        Self.watermarkKey(ownerUserID: ownerUserID)
    }

    static func watermarkKey(ownerUserID: UUID) -> String {
        WatermarkStore.legacyWatermarkKey(ownerUserID: ownerUserID)
    }

    static func markWatermarkAfterFullRecovery(
        ownerUserID: UUID,
        watermark: Int64,
        defaults: UserDefaults = .standard
    ) {
        let store = WatermarkStore(defaults: defaults)
        let selectedShopID = ShopContextSelection.selectedShopID(ownerUserID: ownerUserID, defaults: defaults)
        store.save(
            watermark,
            for: WatermarkStore.Scope(
                ownerUserID: ownerUserID,
                storeIdentity: ShopContextSelection.localStoreIdentity(ownerUserID: ownerUserID, defaults: defaults)
            )
        )
        if selectedShopID == nil {
            defaults.set(Int(watermark), forKey: watermarkKey(ownerUserID: ownerUserID))
        }
    }

    private func lightReconcileKey(
        ownerUserID: UUID,
        storeIdentity: LocalStoreIdentity
    ) -> String {
        let storeID = storeIdentity.storeId
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return "sync.events.lightReconcile.lastAt.\(AccountBindingStore.accountHash(for: ownerUserID)).store.\(storeID)"
    }

    private func shouldRunLightReconcile(
        ownerUserID: UUID,
        storeIdentity: LocalStoreIdentity,
        scope: Task126VerifiedOwnerStoreScope,
        force: Bool
    ) throws -> Bool {
        try Task126OwnerStoreGate.revalidateAutomaticScope(scope, defaults: defaults)
        let key = lightReconcileKey(
            ownerUserID: ownerUserID,
            storeIdentity: storeIdentity
        )
        let now = Date().timeIntervalSince1970
        let minimumIntervalSeconds = 15.0
        if !force,
           let last = defaults.object(forKey: key) as? Double,
           now - last < minimumIntervalSeconds {
            return false
        }
        return true
    }

    private func recordLightReconcileCompleted(
        ownerUserID: UUID,
        storeIdentity: LocalStoreIdentity,
        scope: Task126VerifiedOwnerStoreScope
    ) throws {
        let key = lightReconcileKey(
            ownerUserID: ownerUserID,
            storeIdentity: storeIdentity
        )
        try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
            scope,
            defaults: defaults
        ) {
            defaults.set(Date().timeIntervalSince1970, forKey: key)
        }
    }

    private func protectedRemoteIDs(
        ownerUserID: UUID,
        modelContainer: ModelContainer,
        storeIdentity: LocalStoreIdentity
    ) async throws -> IncrementalApplyProtectedRemoteIDs {
        try await Task.detached(priority: .utility) {
            let context = ModelContext(modelContainer)
            return try pendingRemoteIDs(
                context: context,
                ownerUserID: ownerUserID,
                storeIdentity: storeIdentity
            )
        }.value
    }

    private func classifyEvents(
        _ events: [RemoteSyncEventRow],
        ownerUserID: UUID,
        scopeShopID: UUID,
        protectedIDs: IncrementalApplyProtectedRemoteIDs,
        statusStore: SyncEventApplyStatusStore
    ) -> SyncEventApplyClassification {
        var classification = SyncEventApplyClassification()
        for event in events {
            // The watermark is a single ordered cursor. Once one event cannot
            // be applied, later events cannot be made durable independently:
            // they would be replayed on every retry and catalog-dependent
            // domains could become visible out of order. Stop at the first
            // blocker and let the durable full-recovery path publish one
            // coherent generation before the tail is examined again.
            guard classification.firstBlockedEventID == nil else { break }
            let ids = entityIDs(for: event)
            if event.requiresFullRecovery {
                classification.block(
                    eventID: event.id,
                    reason: "sync_event_backend_requires_full_recovery"
                )
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .blocked,
                    reason: .missingEntityIDs
                )
                continue
            }
            guard isSupportedDomain(event.domain) else {
                classification.block(
                    eventID: event.id,
                    reason: "sync_event_unsupported_domain"
                )
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .blocked,
                    reason: .unsupportedDomain
                )
                continue
            }

            if ids.hasUnrecoverableGap {
                classification.block(
                    eventID: event.id,
                    reason: "sync_event_missing_entity_ids"
                )
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .blocked,
                    reason: .missingEntityIDs
                )
                continue
            }

            if ids.totalIDs > maximumEntityIDs(for: event.domain) {
                classification.block(
                    eventID: event.id,
                    reason: "sync_event_entity_ids_too_large"
                )
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .blocked,
                    reason: .entityIDsTooLarge
                )
                continue
            }

            if protectedIDs.hasCappedImportMarker {
                classification.block(
                    eventID: event.id,
                    reason: "sync_event_dirty_local"
                )
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .blocked,
                    reason: .dirtyLocal
                )
                continue
            }

            // Completeness and the bounded-ID contract are safety checks, not
            // apply decisions. They must run before self-origin suppression;
            // otherwise a malformed event from this device could be skipped
            // and the watermark advanced past data that was never proven.
            if let currentDeviceID,
               isSelfOrigin(event, currentDeviceID: currentDeviceID) {
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .skipped,
                    reason: .selfOrigin
                )
                continue
            }

            if containsProtectedIDs(ids, protectedIDs: protectedIDs) {
                classification.block(
                    eventID: event.id,
                    reason: "sync_event_dirty_local"
                )
                _ = statusStore.record(
                    event: event,
                    ownerUserID: ownerUserID,
                    scopeShopID: scopeShopID,
                    ids: ids,
                    status: .blocked,
                    reason: .dirtyLocal
                )
                continue
            }

            classification.eventsForApply.append(event)
        }
        return classification
    }

    private func maximumEntityIDs(for domain: String) -> Int {
        switch domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "catalog":
            Self.catalogEntityIDsPerEvent
        case "prices":
            Self.priceEntityIDsPerEvent
        case "history":
            Self.historyEntityIDsPerEvent
        default:
            0
        }
    }

    private func recordApplied(
        _ events: [RemoteSyncEventRow],
        ownerUserID: UUID,
        scopeShopID: UUID,
        statusStore: SyncEventApplyStatusStore
    ) {
        for event in events {
            _ = statusStore.record(
                event: event,
                ownerUserID: ownerUserID,
                scopeShopID: scopeShopID,
                ids: entityIDs(for: event),
                status: .applied,
                reason: .applied
            )
        }
    }

    private func recordApplyOutcomes(
        _ events: [RemoteSyncEventRow],
        ownerUserID: UUID,
        scopeShopID: UUID,
        statusStore: SyncEventApplyStatusStore,
        missingRemoteDomains: Set<String>
    ) {
        for event in events {
            let isMissingRemote = missingRemoteDomains.contains(event.domain)
            _ = statusStore.record(
                event: event,
                ownerUserID: ownerUserID,
                scopeShopID: scopeShopID,
                ids: entityIDs(for: event),
                status: isMissingRemote ? .blocked : .applied,
                reason: isMissingRemote ? .missingRemote : .applied
            )
        }
    }

    private func firstDynamicPreflightBlock(
        events: [RemoteSyncEventRow],
        priceRows: [RemoteInventoryProductPriceRow],
        catalog: CatalogIncrementalFetchResult,
        historyRows: [RemoteSharedSheetSessionRow]
    ) -> SyncEventDynamicPreflightBlock? {
        let supplierIDs = Set(catalog.suppliers.map(\.id))
        let categoryIDs = Set(catalog.categories.map(\.id))
        let supplierRows = Dictionary(
            catalog.suppliers.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let categoryRows = Dictionary(
            catalog.categories.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let supplierCounts = catalog.suppliers.reduce(into: [UUID: Int]()) {
            $0[$1.id, default: 0] += 1
        }
        let categoryCounts = catalog.categories.reduce(into: [UUID: Int]()) {
            $0[$1.id, default: 0] += 1
        }
        let productCounts = catalog.products.reduce(into: [UUID: Int]()) {
            $0[$1.id, default: 0] += 1
        }
        let productRows = Dictionary(
            catalog.products.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let prices = Dictionary(
            priceRows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let priceCounts = priceRows.reduce(into: [UUID: Int]()) {
            $0[$1.id, default: 0] += 1
        }
        let historyIDs = Set(historyRows.map(\.remoteID))
        let historyCounts = historyRows.reduce(into: [UUID: Int]()) {
            $0[$1.remoteID, default: 0] += 1
        }
        var seenSupplierNames: [String: UUID] = [:]
        var seenCategoryNames: [String: UUID] = [:]
        var seenProductBarcodes: [String: UUID] = [:]
        var seenPriceLogicalKeys: [String: UUID] = [:]
        var seenHistoryFingerprints: [String: UUID] = [:]

        func collides(
            key: String,
            remoteID: UUID,
            seen: inout [String: UUID]
        ) -> Bool {
            if let existing = seen[key] { return existing != remoteID }
            seen[key] = remoteID
            return false
        }

        func missingRemote(_ event: RemoteSyncEventRow) -> SyncEventDynamicPreflightBlock {
            SyncEventDynamicPreflightBlock(
                event: event,
                recoveryReason: "sync_event_missing_remote",
                statusReason: .missingRemote
            )
        }
        func priceParent(_ event: RemoteSyncEventRow) -> SyncEventDynamicPreflightBlock {
            SyncEventDynamicPreflightBlock(
                event: event,
                recoveryReason: "sync_event_price_parent_not_materializable",
                statusReason: .priceParentNotMaterializable
            )
        }
        func unmaterializable(_ event: RemoteSyncEventRow) -> SyncEventDynamicPreflightBlock {
            SyncEventDynamicPreflightBlock(
                event: event,
                recoveryReason: "sync_event_remote_row_not_materializable",
                statusReason: .remoteRowNotMaterializable
            )
        }
        func activeProductHasMaterializableRelations(_ row: RemoteInventoryProductRow) -> Bool {
            guard row.deletedAt == nil else { return true }
            let supplierIsMaterializable = row.supplierID.map { id in
                supplierCounts[id] == 1
                    && supplierRows[id].map(isMaterializableSupplier) == true
                    && supplierRows[id]?.deletedAt == nil
            } ?? true
            let categoryIsMaterializable = row.categoryID.map { id in
                categoryCounts[id] == 1
                    && categoryRows[id].map(isMaterializableCategory) == true
                    && categoryRows[id]?.deletedAt == nil
            } ?? true
            return supplierIsMaterializable && categoryIsMaterializable
        }

        for event in events.sorted(by: { $0.id < $1.id }) {
            let ids = entityIDs(for: event)
            switch event.domain {
            case "catalog":
                guard ids.supplierIDs.isSubset(of: supplierIDs),
                      ids.categoryIDs.isSubset(of: categoryIDs),
                      ids.productIDs.isSubset(of: Set(productRows.keys)),
                      ids.supplierIDs.allSatisfy({ supplierCounts[$0] == 1 }),
                      ids.categoryIDs.allSatisfy({ categoryCounts[$0] == 1 }),
                      ids.productIDs.allSatisfy({ productCounts[$0] == 1 }) else {
                    return missingRemote(event)
                }
                guard ids.supplierIDs.allSatisfy({
                    supplierRows[$0].map(isMaterializableSupplier) == true
                }), ids.categoryIDs.allSatisfy({
                    categoryRows[$0].map(isMaterializableCategory) == true
                }), ids.productIDs.allSatisfy({
                    productRows[$0].map(isMaterializableProduct) == true
                }) else {
                    return unmaterializable(event)
                }
                guard ids.productIDs.allSatisfy({ id in
                    productRows[id].map(activeProductHasMaterializableRelations) ?? false
                }) else {
                    return unmaterializable(event)
                }
                var relatedSupplierIDs = ids.supplierIDs
                var relatedCategoryIDs = ids.categoryIDs
                for productID in ids.productIDs {
                    guard let product = productRows[productID] else { continue }
                    if let supplierID = product.supplierID { relatedSupplierIDs.insert(supplierID) }
                    if let categoryID = product.categoryID { relatedCategoryIDs.insert(categoryID) }
                    if product.deletedAt == nil,
                       let barcode = SupabasePullPreviewNormalizer.normalizedBarcode(product.barcode),
                       collides(
                           key: barcode,
                           remoteID: product.id,
                           seen: &seenProductBarcodes
                       ) {
                        return unmaterializable(event)
                    }
                }
                for supplierID in relatedSupplierIDs {
                    if let supplier = supplierRows[supplierID],
                       supplier.deletedAt == nil,
                       let name = SupabasePullPreviewNormalizer.normalizedLookupName(supplier.name),
                       collides(key: name, remoteID: supplier.id, seen: &seenSupplierNames) {
                        return unmaterializable(event)
                    }
                }
                for categoryID in relatedCategoryIDs {
                    if let category = categoryRows[categoryID],
                       category.deletedAt == nil,
                       let name = SupabasePullPreviewNormalizer.normalizedLookupName(category.name),
                       collides(key: name, remoteID: category.id, seen: &seenCategoryNames) {
                        return unmaterializable(event)
                    }
                }
            case "prices":
                guard ids.priceIDs.isSubset(of: Set(prices.keys)),
                      ids.priceIDs.allSatisfy({ priceCounts[$0] == 1 }) else {
                    return missingRemote(event)
                }
                guard ids.priceIDs.allSatisfy({
                    prices[$0].map(isMaterializablePrice) == true
                }) else {
                    return unmaterializable(event)
                }
                var referencedProductIDs = Set<UUID>()
                for id in ids.priceIDs {
                    guard let price = prices[id],
                          ids.productIDs.contains(price.productID),
                          productCounts[price.productID] == 1,
                          let product = productRows[price.productID],
                          isMaterializableProduct(product),
                          product.deletedAt == nil,
                          activeProductHasMaterializableRelations(product) else {
                        return priceParent(event)
                    }
                    referencedProductIDs.insert(price.productID)
                }
                guard referencedProductIDs == ids.productIDs else {
                    return priceParent(event)
                }
                for productID in referencedProductIDs {
                    guard let product = productRows[productID] else { continue }
                    if let barcode = SupabasePullPreviewNormalizer.normalizedBarcode(product.barcode),
                       collides(
                           key: barcode,
                           remoteID: product.id,
                           seen: &seenProductBarcodes
                       ) {
                        return unmaterializable(event)
                    }
                    if let supplierID = product.supplierID,
                       let supplier = supplierRows[supplierID],
                       let name = SupabasePullPreviewNormalizer.normalizedLookupName(supplier.name),
                       collides(key: name, remoteID: supplier.id, seen: &seenSupplierNames) {
                        return unmaterializable(event)
                    }
                    if let categoryID = product.categoryID,
                       let category = categoryRows[categoryID],
                       let name = SupabasePullPreviewNormalizer.normalizedLookupName(category.name),
                       collides(key: name, remoteID: category.id, seen: &seenCategoryNames) {
                        return unmaterializable(event)
                    }
                }
                for priceID in ids.priceIDs {
                    guard let price = prices[priceID],
                          let type = SupabasePullPreviewNormalizer.normalizedPriceType(price.type),
                          let effectiveAt = ProductPriceEffectiveAtCanonicalizer.canonicalDate(
                              from: price.effectiveAt
                          ) else {
                        return unmaterializable(event)
                    }
                    let logicalKey = [
                        price.productID.uuidString.lowercased(),
                        type,
                        ProductPriceEffectiveAtCanonicalizer.canonicalString(from: effectiveAt)
                    ].joined(separator: "|")
                    if collides(
                        key: logicalKey,
                        remoteID: price.id,
                        seen: &seenPriceLogicalKeys
                    ) {
                        return unmaterializable(event)
                    }
                }
            case "history":
                guard ids.sessionIDs.isSubset(of: historyIDs),
                      ids.sessionIDs.allSatisfy({ historyCounts[$0] == 1 }) else {
                    return missingRemote(event)
                }
                let rowsByID = Dictionary(
                    historyRows.map { ($0.remoteID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                guard ids.sessionIDs.allSatisfy({
                    rowsByID[$0].map(isMaterializableHistory) == true
                }) else {
                    return unmaterializable(event)
                }
                for sessionID in ids.sessionIDs {
                    guard let row = rowsByID[sessionID], row.deletedAt == nil else { continue }
                    let fingerprint = HistorySessionPayloadCodec.logicalFingerprintHash(for: row)
                    if collides(
                        key: fingerprint,
                        remoteID: row.remoteID,
                        seen: &seenHistoryFingerprints
                    ) {
                        return unmaterializable(event)
                    }
                }
            default:
                return missingRemote(event)
            }
        }
        return nil
    }

    private func isMaterializableSupplier(_ row: RemoteInventorySupplierRow) -> Bool {
        SupabasePullPreviewNormalizer.semanticString(row.name) != nil
            && SupabaseRemoteDateParser.parse(row.updatedAt) != nil
            && isValidOptionalRemoteDate(row.deletedAt)
    }

    private func isMaterializableCategory(_ row: RemoteInventoryCategoryRow) -> Bool {
        SupabasePullPreviewNormalizer.semanticString(row.name) != nil
            && SupabaseRemoteDateParser.parse(row.updatedAt) != nil
            && isValidOptionalRemoteDate(row.deletedAt)
    }

    private func isMaterializableProduct(_ row: RemoteInventoryProductRow) -> Bool {
        SupabasePullPreviewNormalizer.semanticString(row.barcode) != nil
            && SupabaseRemoteDateParser.parse(row.updatedAt) != nil
            && isValidOptionalRemoteDate(row.deletedAt)
            && isValidOptionalRemoteDate(row.primaryImageUpdatedAt)
            && row.purchasePrice.map(isFiniteNumber) ?? true
            && row.retailPrice.map(isFiniteNumber) ?? true
            && row.stockQuantity.map(isFiniteNumber) ?? true
    }

    private func isMaterializablePrice(_ row: RemoteInventoryProductPriceRow) -> Bool {
        SupabasePullPreviewNormalizer.normalizedPriceType(row.type) != nil
            && PriceCanonicalizer.canonicalAmount(from: row.price) != nil
            && ProductPriceEffectiveAtCanonicalizer.canonicalDate(from: row.effectiveAt) != nil
            && ProductPriceEffectiveAtCanonicalizer.canonicalDate(from: row.createdAt) != nil
            && row.updatedAt.map { SupabaseRemoteDateParser.parse($0) != nil } == true
    }

    private func isMaterializableHistory(_ row: RemoteSharedSheetSessionRow) -> Bool {
        guard let fullRow = try? JSONEncoder().encode(row),
              let data = try? JSONEncoder().encode(row.data),
              fullRow.count <= ShopSyncRecoveryLimits.maximumHistoryRowPayloadBytes,
              data.count <= ShopSyncRecoveryLimits.maximumHistoryDataBytes else {
            return false
        }
        if let overlay = row.sessionOverlay {
            guard let bytes = try? JSONEncoder().encode(overlay),
                  bytes.count <= HistorySessionPayloadCodec.maxOverlayBytes else {
                return false
            }
        }
        do {
            guard try HistorySessionPayloadCodec.parseUpdatedAtStrict(row.updatedAt) != nil else {
                return false
            }
            let deletedAt = try HistorySessionPayloadCodec.parseUpdatedAtStrict(row.deletedAt)
            guard deletedAt == nil else { return true }
            guard row.payloadVersion > 0 else { return false }
            _ = try HistorySessionPayloadCodec.parseTimestampStrict(row.timestamp)
            return true
        } catch {
            return false
        }
    }

    private func isValidOptionalRemoteDate(_ raw: String?) -> Bool {
        raw == nil || SupabaseRemoteDateParser.parse(raw) != nil
    }

    private func isFiniteNumber(_ value: Double) -> Bool {
        value.isFinite && !value.isNaN
    }

    private func extractEntityIDs(from events: [RemoteSyncEventRow]) -> SyncEventEntityIDSet {
        events.reduce(into: SyncEventEntityIDSet()) { result, event in
            let ids = entityIDs(for: event)
            switch event.domain {
            case "catalog":
                result.supplierIDs.formUnion(ids.supplierIDs)
                result.categoryIDs.formUnion(ids.categoryIDs)
                result.productIDs.formUnion(ids.productIDs)
            case "prices":
                result.priceIDs.formUnion(ids.priceIDs)
                result.productIDs.formUnion(ids.productIDs)
            case "history":
                result.sessionIDs.formUnion(ids.sessionIDs)
            default:
                break
            }
        }
    }

    private func hasUnrecoverableGap(_ event: RemoteSyncEventRow) -> Bool {
        entityIDs(for: event).hasUnrecoverableGap
    }

    private func entityIDs(for event: RemoteSyncEventRow) -> SyncEventEntityIDSet {
        var ids = SyncEventEntityIDSet(json: event.entityIDs)
        markUnrecoverableGap(for: event, ids: ids, into: &ids)
        return ids
    }

    private func isSupportedDomain(_ domain: String) -> Bool {
        domain == "catalog" || domain == "prices" || domain == "history"
    }

    private func isSelfOrigin(
        _ event: RemoteSyncEventRow,
        currentDeviceID: String
    ) -> Bool {
        let normalized = currentDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        if event.sourceDeviceKey == ShopSyncRecoveryCanonical.sha256(normalized) {
            return true
        }
        // Legacy/test recorder responses may still carry the raw value. The
        // production page adapter rejects it so it can never bypass the new
        // redacted read boundary.
        return event.sourceDeviceKey == nil && event.sourceDeviceID == normalized
    }

    private func containsProtectedIDs(
        _ ids: SyncEventEntityIDSet,
        protectedIDs: IncrementalApplyProtectedRemoteIDs
    ) -> Bool {
        !ids.supplierIDs.isDisjoint(with: protectedIDs.suppliers)
            || !ids.categoryIDs.isDisjoint(with: protectedIDs.categories)
            || !ids.productIDs.isDisjoint(with: protectedIDs.products)
            || !ids.priceIDs.isDisjoint(with: protectedIDs.prices)
            || !ids.sessionIDs.isDisjoint(with: protectedIDs.history)
    }

    private func checkpointWatermark(
        sortedEvents: [RemoteSyncEventRow],
        watermarkBefore: Int64,
        firstBlockedEventID: Int64?
    ) -> Int64 {
        guard let firstBlockedEventID else {
            return sortedEvents.map(\.id).max() ?? watermarkBefore
        }
        return sortedEvents
            .filter { $0.id < firstBlockedEventID }
            .map(\.id)
            .max() ?? watermarkBefore
    }

    private func minEventID(_ lhs: Int64?, _ rhs: Int64?) -> Int64? {
        switch (lhs, rhs) {
        case (.some(let lhs), .some(let rhs)):
            return min(lhs, rhs)
        case (.some(let lhs), .none):
            return lhs
        case (.none, .some(let rhs)):
            return rhs
        case (.none, .none):
            return nil
        }
    }

    private func markUnrecoverableGap(
        for event: RemoteSyncEventRow,
        ids: SyncEventEntityIDSet,
        into result: inout SyncEventEntityIDSet
    ) {
        if event.domain == "catalog", !ids.isCompleteCatalog(changedCount: event.changedCount) {
            result.hasUnrecoverableCatalogGap = true
        }
        if event.domain == "history", !ids.isCompleteHistory(changedCount: event.changedCount) {
            result.hasUnrecoverableHistoryGap = true
        }
        if event.domain == "prices", !ids.isCompletePrices(changedCount: event.changedCount) {
            result.hasUnrecoverablePriceGap = true
        }
    }

}

private nonisolated struct IncrementalLocalHistoryIdentityIndex {
    private var byRemoteID: [UUID: [HistoryEntry]] = [:]
    private var byUID: [UUID: [HistoryEntry]] = [:]
    private var byLogicalFingerprint: [String: [HistoryEntry]] = [:]

    init(entries: [HistoryEntry]) throws {
        guard entries.count <= ShopSyncRecoveryLimits.maximumRows(for: .history) else {
            throw ShopSyncRecoveryContractError.resourceBudgetExceeded(domain: .history)
        }
        for (index, entry) in entries.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            if let remoteID = entry.remoteID {
                byRemoteID[remoteID, default: []].append(entry)
            }
            byUID[entry.uid, default: []].append(entry)
            guard entry.remoteDeletedAt == nil else { continue }
            let snapshot = HistorySessionPayloadSnapshotFactory.snapshot(
                for: entry,
                ensureRemoteID: false
            )
            let fingerprint = HistorySessionPayloadCodec.logicalFingerprintHash(for: snapshot)
            byLogicalFingerprint[fingerprint, default: []].append(entry)
        }
    }

    func hasConflict(with row: RemoteSharedSheetSessionRow) -> Bool {
        var seenIdentity = Set<ObjectIdentifier>()
        let identityMatches = (byRemoteID[row.remoteID] ?? []) + (byUID[row.remoteID] ?? [])
        let uniqueIdentityMatches = identityMatches.filter {
            seenIdentity.insert(ObjectIdentifier($0)).inserted
        }
        // Duplicate physical identities are unsafe even for a tombstone: a
        // dictionary-based apply could otherwise tombstone one row and leave
        // another active while advancing the watermark.
        guard uniqueIdentityMatches.count <= 1 else { return true }
        guard row.deletedAt == nil else { return false }

        let fingerprint = HistorySessionPayloadCodec.logicalFingerprintHash(for: row)
        let logicalMatches = byLogicalFingerprint[fingerprint] ?? []
        guard logicalMatches.count <= 1 else { return true }
        if let identity = uniqueIdentityMatches.first {
            return logicalMatches.contains { $0 !== identity }
        }
        return logicalMatches.first?.remoteID.map { $0 != row.remoteID } ?? false
    }

    func resolvedObjectIdentifier(for row: RemoteSharedSheetSessionRow) -> ObjectIdentifier? {
        var seenIdentity = Set<ObjectIdentifier>()
        let identityMatches = ((byRemoteID[row.remoteID] ?? []) + (byUID[row.remoteID] ?? []))
            .filter { seenIdentity.insert(ObjectIdentifier($0)).inserted }
        guard identityMatches.count <= 1 else { return nil }
        if let identity = identityMatches.first {
            return ObjectIdentifier(identity)
        }
        guard row.deletedAt == nil else { return nil }
        let fingerprint = HistorySessionPayloadCodec.logicalFingerprintHash(for: row)
        let logicalMatches = byLogicalFingerprint[fingerprint] ?? []
        guard logicalMatches.count == 1 else { return nil }
        return ObjectIdentifier(logicalMatches[0])
    }
}

private nonisolated struct SyncEventApplyClassification {
    var eventsForApply: [RemoteSyncEventRow] = []
    var firstBlockedEventID: Int64?
    var requiresFullRecoveryReason: String?

    mutating func block(eventID: Int64, reason: String) {
        guard firstBlockedEventID == nil else { return }
        firstBlockedEventID = eventID
        requiresFullRecoveryReason = reason
    }
}

private nonisolated struct SyncEventMutationCandidate: Sendable {
    let event: RemoteSyncEventRow
    let ids: SyncEventEntityIDSet
}

private nonisolated struct SyncEventAtomicMutationResult: Sendable {
    var appliedEvents: [RemoteSyncEventRow] = []
    var lateProtectedBlock: SyncEventDynamicPreflightBlock?
    var checkpointCommitted = false
    var catalog = TargetedCatalogApplyResult()
    var prices = ProductPriceApplyResult(
        inserted: 0,
        skippedExisting: 0,
        totalConsidered: 0
    )
    var history = HistoryIncrementalApplyRowsResult()
    var catalogApplyMs = 0
    var priceApplyMs = 0
    var historyApplyMs = 0
}

private nonisolated struct SyncEventLateDirtyHistoryError: Error, Sendable {
    let remoteIDs: Set<UUID>
}

private nonisolated struct SyncEventDynamicPreflightBlock: Sendable {
    let event: RemoteSyncEventRow
    let recoveryReason: String
    let statusReason: SyncEventApplyStatusReason
}
