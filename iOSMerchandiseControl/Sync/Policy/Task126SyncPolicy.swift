import Foundation
import SwiftData

nonisolated enum Task126StoreScopeMode: String, Sendable, Equatable {
    case localDefaultStoreOnly
    case remoteStoreAware
}

nonisolated enum Task126CacheMode: String, Sendable, Equatable {
    case logicalScope
    case physicalStore
}

nonisolated struct Task126FeatureFlags: Sendable, Equatable {
    var strictOwnerStoreGate: Bool
    var conflictReviewV2: Bool
    var physicalMultiStoreCache: Bool
}

nonisolated enum Task126SyncPolicy {
    static let defaultStoreId = "default"
    static let syncProtocolVersion = 126
    static let localSchemaVersion = 2
    static let defaultStoreEpoch = 1
    static let maxProductPricePageSize = 500
    static let activeStoreOnly = true
    static let ownerStoreMismatchFailClosed = true
    static let noCrossStorePendingPush = true
    static let storeScopeMode: Task126StoreScopeMode = .localDefaultStoreOnly
    static let cacheMode: Task126CacheMode = .logicalScope
    static let featureFlags = Task126FeatureFlags(
        strictOwnerStoreGate: true,
        conflictReviewV2: true,
        physicalMultiStoreCache: false
    )
}

nonisolated struct Task126ConflictMatrixCase: Sendable, Equatable {
    let id: String
}

nonisolated enum Task126ConflictMatrix {
    static let allCases: [Task126ConflictMatrixCase] = (0...60).map {
        Task126ConflictMatrixCase(id: String(format: "C126-%02d", $0))
    }
}

nonisolated enum Task126ReviewReason: String, Sendable, Equatable, Comparable {
    case sameField
    case deleteVsEdit
    case domainInvariant

    static func < (lhs: Task126ReviewReason, rhs: Task126ReviewReason) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }

    private var sortOrder: Int {
        switch self {
        case .sameField:
            return 0
        case .deleteVsEdit:
            return 1
        case .domainInvariant:
            return 2
        }
    }
}

nonisolated enum Task126ConflictDecision: Sendable, Equatable {
    case autoMerge
    case review(reason: Task126ReviewReason)
}

nonisolated enum Task126ConflictResolver {
    static func resolve(
        localChangedFields: [String],
        remoteChangedFields: [String],
        remoteDeleted: Bool = false,
        domainInvariantViolated: Bool = false
    ) -> Task126ConflictDecision {
        if remoteDeleted || localChangedFields.contains(where: isDeleteMarker) {
            return .review(reason: .deleteVsEdit)
        }
        if domainInvariantViolated {
            return .review(reason: .domainInvariant)
        }

        let local = Set(localChangedFields.map(normalizeField).filter { !$0.isEmpty })
        let remote = Set(remoteChangedFields.map(normalizeField).filter { !$0.isEmpty })
        return local.isDisjoint(with: remote) ? .autoMerge : .review(reason: .sameField)
    }

    private static func normalizeField(_ field: String) -> String {
        field.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isDeleteMarker(_ field: String) -> Bool {
        let normalized = normalizeField(field)
        return normalized == "delete" || normalized == "deletedat" || normalized == "tombstone"
    }
}

nonisolated enum Task126ChangedFieldsContract {
    static func isValid(
        operation: LocalPendingChangeOperation,
        changedFields: [String]
    ) -> Bool {
        switch operation {
        case .update, .upsert:
            return !changedFields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.isEmpty
        case .create, .delete:
            return true
        }
    }
}

nonisolated enum Task126ConflictBatchReview {
    struct Item: Sendable, Equatable {
        var localChangedFields: [String]
        var remoteChangedFields: [String]
        var remoteDeleted: Bool
        var domainInvariantViolated: Bool

        init(
            localChangedFields: [String],
            remoteChangedFields: [String],
            remoteDeleted: Bool = false,
            domainInvariantViolated: Bool = false
        ) {
            self.localChangedFields = localChangedFields
            self.remoteChangedFields = remoteChangedFields
            self.remoteDeleted = remoteDeleted
            self.domainInvariantViolated = domainInvariantViolated
        }
    }

    struct Summary: Sendable, Equatable {
        var autoMergeCount: Int
        var reviewCount: Int
        var reasons: [Task126ReviewReason]
    }

    static func summarize(_ items: [Item]) -> Summary {
        var autoMergeCount = 0
        var reasons: [Task126ReviewReason] = []

        for item in items {
            switch Task126ConflictResolver.resolve(
                localChangedFields: item.localChangedFields,
                remoteChangedFields: item.remoteChangedFields,
                remoteDeleted: item.remoteDeleted,
                domainInvariantViolated: item.domainInvariantViolated
            ) {
            case .autoMerge:
                autoMergeCount += 1
            case .review(let reason):
                reasons.append(reason)
            }
        }

        return Summary(
            autoMergeCount: autoMergeCount,
            reviewCount: reasons.count,
            reasons: Array(Set(reasons)).sorted()
        )
    }
}

nonisolated enum Task126ProductPriceDecision: String, Sendable, Equatable {
    case append
    case dedupe
    case reviewStale
}

nonisolated enum Task126ProductPriceHistoryPolicy {
    static func resolve(
        existingCanonicalPrice: String?,
        incomingCanonicalPrice: String
    ) -> Task126ProductPriceDecision {
        guard let existingCanonicalPrice else {
            return .append
        }
        return existingCanonicalPrice == incomingCanonicalPrice ? .dedupe : .reviewStale
    }

    static func pageLimit(requested: Int) -> Int {
        min(max(1, requested), Task126SyncPolicy.maxProductPricePageSize)
    }
}

nonisolated struct Task126OwnerStoreScope: Sendable, Equatable {
    var ownerHash: String
    var storeId: String
    var localStoreId: String
    var syncProtocolVersion: Int
    var schemaVersion: Int
    var storeEpoch: Int

    init(
        ownerHash: String,
        storeId: String?,
        localStoreId: String?,
        syncProtocolVersion: Int = Task126SyncPolicy.syncProtocolVersion,
        schemaVersion: Int = Task126SyncPolicy.localSchemaVersion,
        storeEpoch: Int = Task126SyncPolicy.defaultStoreEpoch
    ) {
        self.ownerHash = ownerHash.trimmingCharacters(in: .whitespacesAndNewlines)
        self.storeId = Self.normalizedStoreId(storeId)
        self.localStoreId = Self.normalizedLocalStoreId(localStoreId, storeId: self.storeId)
        self.syncProtocolVersion = syncProtocolVersion
        self.schemaVersion = schemaVersion
        self.storeEpoch = storeEpoch
    }

    static func normalizedStoreId(_ value: String?) -> String {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Task126SyncPolicy.defaultStoreId : trimmed
    }

    static func normalizedLocalStoreId(_ value: String?, storeId: String) -> String {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "local-\(storeId)" : trimmed
    }
}

nonisolated enum Task126OwnerStoreGateReason: String, Sendable, Equatable {
    case ownerMismatch
    case storeMismatch
    case localStoreMismatch
    case schemaMismatch
}

nonisolated enum Task126OwnerStoreGateDecision: Sendable, Equatable {
    case allowed
    case blocked(reason: Task126OwnerStoreGateReason)
}

nonisolated struct Task126VerifiedOwnerStoreScope: Sendable, Equatable {
    let ownerUserID: UUID
    let accountHash: String
    let shopID: UUID
    let storeIdentity: LocalStoreIdentity
    let deviceInstallID: String
    let deviceIdentityHash: String
    let pendingReplacement: AccountBinding?
    let leaseGeneration: UInt64
}

nonisolated enum Task126OwnerStoreGateError: Error, Sendable, Equatable {
    case cancelled
    case activeAccountMismatch
    case shopContextUnavailable
    case bindingMismatch
    case replacementInterrupted
    case scopeChanged
    case retiredStoreGeneration
    case localModelUnavailable
    case localRemoteConflictRequiresReview
}

nonisolated enum Task126OwnerStoreGate {
    @TaskLocal static var currentAutomaticScope: Task126VerifiedOwnerStoreScope?

    private static let leaseStore = Task126AutomaticScopeLeaseStore()

    private static let activeAccountKey = "mobile.shopContext.activeAccountHash.v1"
    private static let blockedShopStatuses: Set<String> = [
        "blocked",
        "deleted",
        "disabled",
        "inactive",
        "revoked",
        "suspended"
    ]

    /// Captures the already-resolved owner/shop boundary used by automatic
    /// providers. This deliberately has no default-shop or anonymous fallback.
    static func captureAutomaticScope(
        ownerUserID: UUID,
        defaults: UserDefaults = .standard,
        allowsPendingReplacement: Bool = false,
        allowsPendingSameScopeRecovery: Bool = false
    ) throws -> Task126VerifiedOwnerStoreScope {
        #if DEBUG
        if Task144RootObservation.enabled {
            return try observeCaptureAutomaticScope(ownerUserID: ownerUserID, defaults: defaults,
                allowsPendingReplacement: allowsPendingReplacement,
                allowsPendingSameScopeRecovery: allowsPendingSameScopeRecovery)
        }
        #endif
        return try leaseStore.withCurrentLease { leaseGeneration in
            guard !Task.isCancelled else {
                throw Task126OwnerStoreGateError.cancelled
            }

            let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
            let activeAccountHash = defaults.string(forKey: activeAccountKey)
            guard activeAccountHash == accountHash else {
#if DEBUG
                if ProcessInfo.processInfo.environment["TEST_RUNNER_TASK145_B6_OBSERVE"] == "1" {
                    // The ORIGINAL guard's single read only. No account values,
                    // binding/readiness queries or authority/behavior changes.
                    NSLog("%@", "TASK145_B6_SCOPE_ACCOUNT present.\(activeAccountHash != nil) matches.false")
                }
#endif
                throw Task126OwnerStoreGateError.activeAccountMismatch
            }

            let selectedShopStore = SelectedShopStore(defaults: defaults)
            guard selectedShopStore.isResolutionReady(accountHash: accountHash),
                  let selectedShop = selectedShopStore.selectedShop(accountHash: accountHash),
                  selectedShop.selectable,
                  !blockedShopStatuses.contains(
                    selectedShop.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                  ) else {
                throw Task126OwnerStoreGateError.shopContextUnavailable
            }

            let storeIdentity = selectedShop.localStoreIdentity
            let bindingStore = AccountBindingStore(defaults: defaults)
            let deviceInstallID = try DeviceInstallIDStore(defaults: defaults)
                .requireDeviceInstallID()
            let deviceIdentityHash = DeviceInstallIDStore.identityHash(for: deviceInstallID)

            let pendingReplacement: AccountBinding?
            if bindingStore.hasPendingReplacementJournal {
                guard let recovery = bindingStore.pendingRecoveryJournal,
                      (allowsPendingReplacement
                        || (allowsPendingSameScopeRecovery
                            && recovery.mode == .sameScopeRecovery)),
                      let replacement = bindingStore.pendingReplacement,
                      replacement.accountHash == accountHash,
                      replacement.storeIdentity == storeIdentity,
                      recovery.replacement == replacement,
                      recovery.deviceIdentityHash == deviceIdentityHash else {
                    throw Task126OwnerStoreGateError.replacementInterrupted
                }
                if recovery.mode == .sameScopeRecovery {
                    guard let binding = bindingStore.currentBinding,
                          binding.accountHash == accountHash,
                          binding.storeIdentity == storeIdentity else {
                        throw Task126OwnerStoreGateError.bindingMismatch
                    }
                }
                pendingReplacement = replacement
            } else {
                guard let binding = bindingStore.currentBinding,
                      binding.accountHash == accountHash,
                      binding.storeIdentity == storeIdentity else {
                    throw Task126OwnerStoreGateError.bindingMismatch
                }
                pendingReplacement = nil
            }

            return Task126VerifiedOwnerStoreScope(
                ownerUserID: ownerUserID,
                accountHash: accountHash,
                shopID: selectedShop.shopID,
                storeIdentity: storeIdentity,
                deviceInstallID: deviceInstallID,
                deviceIdentityHash: deviceIdentityHash,
                pendingReplacement: pendingReplacement,
                leaseGeneration: leaseGeneration
            )
        }
    }

    #if DEBUG
    private static func observeCaptureAutomaticScope(
        ownerUserID: UUID,
        defaults: UserDefaults = .standard,
        allowsPendingReplacement: Bool = false,
        allowsPendingSameScopeRecovery: Bool = false
    ) throws -> Task126VerifiedOwnerStoreScope {
        let observation = Task144RootObservation.Evaluation("scope-capture-denied", callsite: "Task126.captureAutomaticScope")
        do {
        return try leaseStore.withCurrentLease { leaseGeneration in
            guard observation.check(!Task.isCancelled, "not-cancelled") else {
                throw Task126OwnerStoreGateError.cancelled
            }

            let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
            guard observation.check(defaults.string(forKey: activeAccountKey) == accountHash, "active-account") else {
                throw Task126OwnerStoreGateError.activeAccountMismatch
            }

            let selectedShopStore = SelectedShopStore(defaults: defaults)
            guard observation.check(selectedShopStore.isResolutionReady(accountHash: accountHash), "resolution-ready"),
                  let selectedShop = observation.optional(selectedShopStore.selectedShop(accountHash: accountHash), "selected-shop"),
                  observation.check(selectedShop.selectable, "selected-shop-selectable"),
                  observation.check(!blockedShopStatuses.contains(
                    selectedShop.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                  ), "selected-shop-status-allowed") else {
                throw Task126OwnerStoreGateError.shopContextUnavailable
            }

            let storeIdentity = selectedShop.localStoreIdentity
            let bindingStore = AccountBindingStore(defaults: defaults)
            let deviceInstallID = try observation.required("device-install", {
                try DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID()
            })
            let deviceIdentityHash = DeviceInstallIDStore.identityHash(for: deviceInstallID)

            let pendingReplacement: AccountBinding?
            if bindingStore.hasPendingReplacementJournal {
                observation.note("pending-journal-present", true)
                guard let recovery = observation.optional(bindingStore.pendingRecoveryJournal, "recovery-journal"),
                      observation.check((allowsPendingReplacement
                        || (allowsPendingSameScopeRecovery
                            && recovery.mode == .sameScopeRecovery)), "pending-mode-allowed"),
                      let replacement = observation.optional(bindingStore.pendingReplacement, "pending-replacement"),
                      observation.check(replacement.accountHash == accountHash, "replacement-account"),
                      observation.check(replacement.storeIdentity == storeIdentity, "replacement-store"),
                      observation.check(recovery.replacement == replacement, "journal-replacement"),
                      observation.check(recovery.deviceIdentityHash == deviceIdentityHash, "journal-device") else {
                    throw Task126OwnerStoreGateError.replacementInterrupted
                }
                if recovery.mode == .sameScopeRecovery {
                    guard let binding = observation.optional(bindingStore.currentBinding, "current-binding"),
                          observation.check(binding.accountHash == accountHash, "binding-account"),
                          observation.check(binding.storeIdentity == storeIdentity, "binding-store") else {
                        throw Task126OwnerStoreGateError.bindingMismatch
                    }
                }
                pendingReplacement = replacement
            } else {
                observation.note("pending-journal-present", false)
                guard let binding = observation.optional(bindingStore.currentBinding, "current-binding"),
                      observation.check(binding.accountHash == accountHash, "binding-account"),
                      observation.check(binding.storeIdentity == storeIdentity, "binding-store") else {
                    throw Task126OwnerStoreGateError.bindingMismatch
                }
                pendingReplacement = nil
            }

            return Task126VerifiedOwnerStoreScope(
                ownerUserID: ownerUserID,
                accountHash: accountHash,
                shopID: selectedShop.shopID,
                storeIdentity: storeIdentity,
                deviceInstallID: deviceInstallID,
                deviceIdentityHash: deviceIdentityHash,
                pendingReplacement: pendingReplacement,
                leaseGeneration: leaseGeneration
            )
        }
        } catch {
            observation.finish(false, branch: Task144RootObservation.errorCategory(error))
            throw error
        }
    }

    #endif

    /// Re-reads every mutable identity component. A change while an async
    /// remote call is suspended invalidates the captured scope before another
    /// remote mutation or local commit can occur.
    static func revalidateAutomaticScope(
        _ expected: Task126VerifiedOwnerStoreScope,
        defaults: UserDefaults = .standard
    ) throws {
        guard !Task.isCancelled else {
            #if DEBUG
            Task144RootObservation.record("scope-revalidate-denied", "first-failed.not-cancelled;error.Task126OwnerStoreGateError.cancelled;later.NOT_EVALUATED", callsite: "Task126.revalidateAutomaticScope")
            #endif
            throw Task126OwnerStoreGateError.cancelled
        }
        let current = try captureAutomaticScope(
            ownerUserID: expected.ownerUserID,
            defaults: defaults,
            allowsPendingReplacement: expected.pendingReplacement != nil
        )
        guard current == expected else {
            #if DEBUG
            Task144RootObservation.record("scope-revalidate-denied", "first-failed.full-current-scope-equality;error.Task126OwnerStoreGateError.scopeChanged;owner-match.\(current.ownerUserID == expected.ownerUserID);account-match.\(current.accountHash == expected.accountHash);shop-match.\(current.shopID == expected.shopID);store-match.\(current.storeIdentity == expected.storeIdentity);device-install-match.\(current.deviceInstallID == expected.deviceInstallID);device-identity-match.\(current.deviceIdentityHash == expected.deviceIdentityHash);pending-replacement-match.\(current.pendingReplacement == expected.pendingReplacement);lease-generation-match.\(current.leaseGeneration == expected.leaseGeneration)", callsite: "Task126.revalidateAutomaticScope")
            #endif
            throw Task126OwnerStoreGateError.scopeChanged
        }
    }

    #if DEBUG
    /// Passive counter only. This creates no scope and never renews a writer lease.
    static var automaticScopeLeaseGenerationForObservation: UInt64 {
        leaseStore.withCurrentLease { $0 }
    }
    #endif

    /// Invalidates already-captured work synchronously. The orchestrator calls
    /// this before asynchronous auth/shop refresh can update persisted state.
    static func invalidateAutomaticScopeLease() {
        leaseStore.invalidate()
    }

    static func withAutomaticScopeLeaseInvalidated<Result>(
        _ mutation: () throws -> Result
    ) rethrows -> Result {
        try leaseStore.withInvalidatedLease(mutation)
    }

    /// Preferred writer primitive. The context is materialized only after the
    /// mutation lease has been acquired, so its identity map cannot contain a
    /// pre-incremental snapshot that would overwrite newer remote metadata.
    static func withLocalMutationFence<Result>(
        modelContainer: ModelContainer,
        ownerUserID: UUID?,
        defaults: UserDefaults = .standard,
        expectedAutomaticScope: Task126VerifiedOwnerStoreScope? = nil,
        _ mutation: (ModelContext) throws -> Result
    ) throws -> Result {
        if let expectedAutomaticScope {
            guard expectedAutomaticScope.ownerUserID == ownerUserID else {
                throw Task126OwnerStoreGateError.scopeChanged
            }
            try revalidateAutomaticScope(expectedAutomaticScope, defaults: defaults)
        }
        return try leaseStore.withCurrentLease { generation in
            if let expectedAutomaticScope {
                try Task.checkCancellation()
                guard expectedAutomaticScope.leaseGeneration == generation else {
                    throw Task126OwnerStoreGateError.scopeChanged
                }
            }
            switch leaseStore.localMutationContainerStateWithLeaseHeld(modelContainer) {
            case .retired:
                throw Task126OwnerStoreGateError.retiredStoreGeneration
            case .active:
                if leaseStore.activeManifestWithLeaseHeld(modelContainer) != nil,
                   !permitsSameScopeLocalAccessWithLeaseHeld(
                       modelContainer: modelContainer, ownerUserID: ownerUserID, defaults: defaults
                   ) {
                    throw Task126OwnerStoreGateError.bindingMismatch
                }
                let bindingStore = AccountBindingStore(defaults: defaults)
                guard !bindingStore.hasPendingReplacementJournal
                    || permitsSameScopeLocalAccessWithLeaseHeld(
                        modelContainer: modelContainer, ownerUserID: ownerUserID, defaults: defaults
                    ) else {
                    throw Task126OwnerStoreGateError.replacementInterrupted
                }
                if let ownerUserID {
                    let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
                    guard defaults.string(forKey: activeAccountKey) == accountHash,
                          let binding = bindingStore.currentBinding,
                          binding.accountHash == accountHash,
                          let selectedShop = SelectedShopStore(defaults: defaults)
                            .selectedShop(accountHash: accountHash),
                          selectedShop.selectable,
                          selectedShop.canWrite,
                          let device = try? DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID(),
                          !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(
                            accountHash: accountHash, shopID: selectedShop.shopID,
                            deviceIdentityHash: DeviceInstallIDStore.identityHash(for: device)),
                          !blockedShopStatuses.contains(
                            selectedShop.status
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .lowercased()
                          ),
                          selectedShop.localStoreIdentity == binding.storeIdentity else {
                        throw Task126OwnerStoreGateError.bindingMismatch
                    }
                } else {
                    guard defaults.string(forKey: activeAccountKey) == nil,
                          bindingStore.currentBinding == nil else {
                        throw Task126OwnerStoreGateError.bindingMismatch
                    }
                }
            case .unregistered:
                // In-memory/unit-test and SwiftUI preview containers are not an
                // application generation. They still receive a fresh context
                // and the same serialization fence, but have no persisted
                // account/shop state to validate. Every production root
                // container is registered by SyncStoreGenerationController.
                break
            }
            let freshContext = ModelContext(modelContainer)
            freshContext.autosaveEnabled = false
            try leaseStore.markDurableProofDirtyWithLeaseHeld(modelContainer)
            let result: Result
            do {
                #if DEBUG
                if PilotCommitTrace.b6ObservationEnabled {
                    // Value-only observation of the lease already held here; never
                    // call capture/revalidate or acquire the same lock from the hook.
                    result = try PilotCommitTrace.B6Context.$localLeaseGeneration.withValue(generation) {
                        try mutation(freshContext)
                    }
                } else { result = try mutation(freshContext) }
                #else
                result = try mutation(freshContext)
                #endif
            } catch {
                // This context belongs exclusively to this mutation. Release
                // unsaved models even if a relationship graph retains them.
                freshContext.rollback()
                throw error
            }
            leaseStore.finishAcceptedLocalWriteWithLeaseHeld(modelContainer, ownerUserID: ownerUserID)
            return result
        }
    }

    /// Registers a generation container without making unrelated test or
    /// preview containers invalid. Registrations are weak and are pruned on
    /// every access, so repeated recovery generations remain bounded.
    static func registerActiveGenerationContainer(
        _ container: ModelContainer, manifest: SyncStoreGenerationManifest? = nil
    ) {
        leaseStore.registerActiveContainer(container, manifest: manifest)
    }

    /// Local authorization uses the coherent generation opened by the
    /// controller and durable scope binding, independently of cloud freshness.
    /// A journal for another account/shop, an unknown journal, and preview
    /// containers can never grant this exception to the mutation fence.
    static func permitsSameScopeLocalAccess(
        modelContainer: ModelContainer, ownerUserID: UUID?, defaults: UserDefaults = .standard
    ) -> Bool {
        #if DEBUG
        let cachedCost = Task144RootObservation.beginCachedCatalogSynchronousCost()
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("gate-access", startedAt: cachedCost) }
        #endif
        return leaseStore.withCurrentLease { _ in
            permitsSameScopeLocalAccessWithLeaseHeld(
                modelContainer: modelContainer, ownerUserID: ownerUserID, defaults: defaults
            )
        }
    }

    private static func permitsSameScopeLocalAccessWithLeaseHeld(
        modelContainer: ModelContainer, ownerUserID: UUID?, defaults: UserDefaults
    ) -> Bool {
        ownerUserID != nil && leaseStore.hasCurrentLocalBodyProofWithLeaseHeld(modelContainer)
            && permitsSameScopeLocalAuthorityWithLeaseHeld(
                modelContainer: modelContainer, ownerUserID: ownerUserID, defaults: defaults)
    }

    static func permitsSameScopeLocalRead(
        _ domain: Task126LocalReadDomain, modelContainer: ModelContainer,
        ownerUserID: UUID?, defaults: UserDefaults = .standard
    ) -> Bool {
        #if DEBUG
        let cachedCost = Task144RootObservation.beginCachedCatalogSynchronousCost()
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("gate-read", startedAt: cachedCost) }
        #endif
        return leaseStore.withCurrentLease { generation in
            permitsLocalReadWithLeaseHeld(domain, modelContainer: modelContainer,
                ownerUserID: ownerUserID, defaults: defaults, generation: generation)
        }
    }

    private static func permitsLocalReadWithLeaseHeld(
        _ domain: Task126LocalReadDomain, modelContainer: ModelContainer,
        ownerUserID: UUID?, defaults: UserDefaults, generation: UInt64
    ) -> Bool {
        guard permitsSameScopeLocalAuthorityWithLeaseHeld(
            modelContainer: modelContainer, ownerUserID: ownerUserID, defaults: defaults) else { return false }
        return leaseStore.hasCurrentLocalBodyProofWithLeaseHeld(modelContainer)
            || leaseStore.hasCurrentLocalReadProofWithLeaseHeld(modelContainer, domain: domain, generation: generation)
    }

    /// The read-only witness is invalidated on a scope transition, including
    /// returning to the same shop. It never grants network or write authority.
    static func qualifiedLocalRead(
        _ domain: Task126LocalReadDomain, modelContainer: ModelContainer,
        ownerUserID: UUID?, defaults: UserDefaults = .standard
    ) -> (manifest: SyncStoreGenerationManifest, lease: UInt64)? {
        leaseStore.withCurrentLease { generation in
            guard permitsLocalReadWithLeaseHeld(domain, modelContainer: modelContainer,
                ownerUserID: ownerUserID, defaults: defaults, generation: generation),
                let manifest = leaseStore.activeManifestWithLeaseHeld(modelContainer) else { return nil }
            return (manifest, generation)
        }
    }

    private static func permitsSameScopeLocalAuthorityWithLeaseHeld(
        modelContainer: ModelContainer, ownerUserID: UUID?, defaults: UserDefaults
    ) -> Bool {
        guard let ownerUserID,
              let manifest = leaseStore.activeManifestWithLeaseHeld(modelContainer) else { return false }
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let bindingStore = AccountBindingStore(defaults: defaults)
        guard defaults.string(forKey: activeAccountKey) == accountHash,
              manifest.accountHash == accountHash,
              let binding = bindingStore.currentBinding,
              binding.accountHash == accountHash,
              binding.storeIdentity == manifest.storeIdentity,
              let selectedShop = SelectedShopStore(defaults: defaults).selectedShop(accountHash: accountHash),
              selectedShop.shopID == manifest.shopID,
              selectedShop.localStoreIdentity == manifest.storeIdentity,
              selectedShop.selectable,
              !blockedShopStatuses.contains(selectedShop.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
              let deviceInstallID = try? DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID(),
              DeviceInstallIDStore.identityHash(for: deviceInstallID) == manifest.deviceIdentityHash,
              !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(
                accountHash: accountHash, shopID: manifest.shopID,
                deviceIdentityHash: manifest.deviceIdentityHash) else { return false }
        guard bindingStore.hasPendingReplacementJournal else { return true }
        guard let journal = bindingStore.pendingRecoveryJournal,
              journal.mode == .sameScopeRecovery,
              journal.replacement.accountHash == accountHash,
              journal.replacement.storeIdentity == manifest.storeIdentity,
              journal.deviceIdentityHash == manifest.deviceIdentityHash else { return false }
        return true
    }

    /// Must only be called while the Task126 lease is already held. Retiring
    /// the old physical container in the same critical section as publication
    /// makes queued writers fail closed after the atomic generation switch.
    static func replaceActiveGenerationContainerWithLeaseHeld(
        old: ModelContainer,
        new: ModelContainer,
        manifest: SyncStoreGenerationManifest? = nil
    ) {
        leaseStore.replaceActiveContainerWithLeaseHeld(old: old, new: new, manifest: manifest)
    }

    /// Validates a background/batched writer that owns an explicit container
    /// while its already-validated automatic scope lease is held.
    static func validateLocalMutationContainerWithLeaseHeld(
        _ container: ModelContainer
    ) throws {
        try leaseStore.validateLocalMutationContainerWithLeaseHeld(container)
    }

    static func activeManifestWithLeaseHeld(_ container: ModelContainer) -> SyncStoreGenerationManifest? {
        leaseStore.activeManifestWithLeaseHeld(container)
    }

    static func validateCheckpointContainerWithLeaseHeld(_ container: ModelContainer) throws {
        guard leaseStore.localMutationContainerStateWithLeaseHeld(container) != .retired else {
            throw Task126OwnerStoreGateError.retiredStoreGeneration
        }
    }

    static func configureLocalBodyFence(
        container: ModelContainer, proven: Bool,
        invalidateDurableProof: (@Sendable () throws -> Void)? = nil,
        didCommit: (@Sendable (UUID?) -> Void)? = nil,
        provider: @escaping @Sendable () -> SyncStoreActiveMutationFence?
    ) {
        leaseStore.withCurrentLease { _ in
            leaseStore.configureLocalBodyFenceWithLeaseHeld(container, proven: proven,
                invalidateDurableProof: invalidateDurableProof, didCommit: didCommit, provider: provider)
        }
    }

    static func configureLocalBodyFenceWithLeaseHeld(
        container: ModelContainer, proven: Bool,
        invalidateDurableProof: (@Sendable () throws -> Void)? = nil,
        didCommit: (@Sendable (UUID?) -> Void)? = nil,
        provider: @escaping @Sendable () -> SyncStoreActiveMutationFence?
    ) {
        leaseStore.configureLocalBodyFenceWithLeaseHeld(container, proven: proven,
            invalidateDurableProof: invalidateDurableProof, didCommit: didCommit, provider: provider)
    }

    static func markDurableProofDirtyWithLeaseHeld(_ container: ModelContainer) throws {
        try leaseStore.markDurableProofDirtyWithLeaseHeld(container)
    }

    static func saveTrackedLocalChangesWithLeaseHeld(_ context: ModelContext) throws {
        if context.hasChanges {
            try markDurableProofDirtyWithLeaseHeld(context.container)
        }
        try context.save()
    }

    /// For existing manual/batched apply boundaries that arrive without the
    /// writer lease. Explicitly fenced callers use the lease-held variant.
    static func saveTrackedLocalChanges(_ context: ModelContext) throws {
        let save = {
            try validateCheckpointContainerWithLeaseHeld(context.container)
            try saveTrackedLocalChangesWithLeaseHeld(context)
        }
        if let scope = currentAutomaticScope {
            try leaseStore.withValidatedLease(expectedGeneration: scope.leaseGeneration, operation: save)
        } else {
            try leaseStore.withCurrentLease { _ in try save() }
        }
    }

    static func localBodyProofAdmissionGeneration() -> UInt64 {
        leaseStore.withCurrentLease { $0 }
    }

    static func hasCurrentLocalBodyProof(_ container: ModelContainer) -> Bool {
        leaseStore.withCurrentLease { _ in leaseStore.hasCurrentLocalBodyProofWithLeaseHeld(container) }
    }

    static func acceptLocalReadProof(container: ModelContainer, domain: Task126LocalReadDomain,
                                     ownerUserID: UUID?, defaults: UserDefaults,
                                     admissionGeneration: UInt64, fence: SyncStoreActiveMutationFence) -> Bool {
        leaseStore.withCurrentLease { generation in
            guard generation == admissionGeneration,
                  permitsSameScopeLocalAuthorityWithLeaseHeld(
                    modelContainer: container, ownerUserID: ownerUserID, defaults: defaults) else { return false }
            return leaseStore.acceptLocalReadProofWithLeaseHeld(container, domain: domain, generation: generation, fence: fence)
        }
    }

    /// Opportunistically admit read-only capabilities from an authenticated
    /// cache hit. The worker already holds the latest-binding key lock. Never
    /// wait for the lease here: finalization can hold the lease while sealing
    /// that same key. The regular MainActor publication remains the fallback.
    static func acceptCachedLocalReadProofs(container: ModelContainer,
                                            manifest: SyncStoreGenerationManifest,
                                            publication: Task126CachedReadPublication,
                                            fence: SyncStoreActiveMutationFence,
                                            validatingCurrentPhysicalProof: () -> Bool) -> Bool {
        leaseStore.tryWithCurrentLease { generation in
            guard generation == publication.admissionGeneration,
                  !Task.isCancelled,
                  leaseStore.activeManifestWithLeaseHeld(container) == manifest,
                  validatingCurrentPhysicalProof(),
                  permitsSameScopeLocalAuthorityWithLeaseHeld(modelContainer: container,
                    ownerUserID: publication.ownerUserID, defaults: publication.defaults) else { return false }
            return leaseStore.acceptCachedLocalReadProofsWithLeaseHeld(container,
                generation: generation, fence: fence, publication: publication)
        } ?? false
    }

    /// An unchanged local domain readback may outlive a same-scope resolver
    /// refresh. Recheck its current authority and physical fence under the
    /// current lease; this grants neither a complete body proof nor a writer.
    static func acceptCurrentLocalReadProof(container: ModelContainer, domain: Task126LocalReadDomain,
                                            ownerUserID: UUID?, defaults: UserDefaults,
                                            fence: SyncStoreActiveMutationFence) -> Bool {
        leaseStore.withCurrentLease { generation in
            guard permitsSameScopeLocalAuthorityWithLeaseHeld(
                modelContainer: container, ownerUserID: ownerUserID, defaults: defaults) else { return false }
            return leaseStore.acceptLocalReadProofWithLeaseHeld(container, domain: domain,
                generation: generation, fence: fence)
        }
    }

    static func clearLocalReadProofs(_ container: ModelContainer) {
        leaseStore.withCurrentLease { _ in leaseStore.clearLocalReadProofsWithLeaseHeld(container) }
    }

    static func acceptLocalBodyProof(container: ModelContainer, generation: UInt64,
                                    fence: SyncStoreActiveMutationFence) -> Bool {
        leaseStore.withCurrentLease { current in
            guard current == generation else { return false }
            return leaseStore.acceptLocalBodyProofWithLeaseHeld(container, fence: fence)
        }
    }

    /// A readback may outlive a same-provenance resolver refresh. Current
    /// authorization and the unchanged physical fence are checked atomically;
    /// no captured writer scope or retired container lease is renewed.
    static func acceptLocalBodyProof(container: ModelContainer, fence: SyncStoreActiveMutationFence,
                                     didAcceptProof: () -> Void = {},
                                     validatingCurrentAuthority: () -> Bool) -> Bool {
        leaseStore.withCurrentLease { _ in
            guard validatingCurrentAuthority() else { return false }
            guard leaseStore.acceptLocalBodyProofWithLeaseHeld(container, fence: fence) else { return false }
            // Optional physical memo persistence AFTER acceptance, still under
            // this same lease. Existing callers keep the no-op default.
            didAcceptProof()
            return true
        }
    }

    static func finishAcceptedLocalWriteWithLeaseHeld(_ container: ModelContainer, ownerUserID: UUID? = nil) {
        leaseStore.finishAcceptedLocalWriteWithLeaseHeld(container, ownerUserID: ownerUserID)
    }

    /// Continuation authority requires a registered application generation;
    /// the preview-compatible writer validation above intentionally does not.
    static func validateRegisteredActiveContainerWithLeaseHeld(
        _ container: ModelContainer
    ) throws {
        guard leaseStore.localMutationContainerStateWithLeaseHeld(container) == .active else {
            throw Task126OwnerStoreGateError.retiredStoreGeneration
        }
    }

    /// Resolves an identity captured as a value before the lease inside the
    /// newly-created writer context. Persistent model instances themselves
    /// must never cross into the fenced closure.
    static func requireLocalModel<Model: PersistentModel>(
        _ type: Model.Type,
        id: PersistentIdentifier,
        in context: ModelContext
    ) throws -> Model {
        // `model(for:)` can return a typed fault after another context has
        // physically deleted the row; touching that fault traps instead of
        // throwing. An explicit fetch is existence-safe. The stable ID remains
        // an anti-alias check; domain-specific callers additionally validate
        // remote/logical identity where applicable.
        let descriptor = FetchDescriptor<Model>(
            predicate: #Predicate<Model> { $0.persistentModelID == id }
        )
        guard let model = try context.fetch(descriptor).first else {
            throw Task126OwnerStoreGateError.localModelUnavailable
        }
        return model
    }

    /// Atomically rejects stale automatic work, invalidates its lease and then
    /// performs the terminal scope mutation. This is used when a successful
    /// recovery clears its journal so auth/shop drift cannot win between the
    /// final validation and the durable clear.
    static func withValidatedAutomaticScopeLeaseInvalidated<Result>(
        expectedGeneration: UInt64,
        _ mutation: () throws -> Result
    ) throws -> Result {
        try leaseStore.withValidatedInvalidatedLease(
            expectedGeneration: expectedGeneration,
            mutation: mutation
        )
    }

    static func withAutomaticScope<Result>(
        _ scope: Task126VerifiedOwnerStoreScope,
        operation: () async throws -> Result
    ) async rethrows -> Result {
        try await $currentAutomaticScope.withValue(scope, operation: operation)
    }

    static func requireCurrentAutomaticScope(
        ownerUserID: UUID,
        defaults: UserDefaults = .standard
    ) throws -> Task126VerifiedOwnerStoreScope {
        guard let scope = currentAutomaticScope,
              scope.ownerUserID == ownerUserID else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        try revalidateAutomaticScope(scope, defaults: defaults)
        return scope
    }

    static func requireCurrentAutomaticScope(
        defaults: UserDefaults = .standard
    ) throws -> Task126VerifiedOwnerStoreScope {
        guard let scope = currentAutomaticScope else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        try revalidateAutomaticScope(scope, defaults: defaults)
        return scope
    }

    /// Linearizes a synchronous local commit with auth/shop invalidation. Manual
    /// workflows have no automatic TaskLocal scope and therefore keep their
    /// existing behavior.
    static func withCurrentAutomaticScopeLeaseIfPresent<Result>(
        _ operation: () throws -> Result
    ) throws -> Result {
        guard let scope = currentAutomaticScope else {
            return try operation()
        }
        return try leaseStore.withValidatedLease(
            expectedGeneration: scope.leaseGeneration,
            operation: operation
        )
    }

    /// Linearizes a synchronous commit made by work that carries an explicit
    /// captured scope (for example a `Task.detached`, which has no TaskLocal).
    /// Revalidation must happen before taking the non-recursive lease lock.
    static func withValidatedAutomaticScopeLease<Result>(
        _ scope: Task126VerifiedOwnerStoreScope,
        defaults: UserDefaults = .standard,
        operation: () throws -> Result
    ) throws -> Result {
        try revalidateAutomaticScope(scope, defaults: defaults)
        return try leaseStore.withValidatedLease(
            expectedGeneration: scope.leaseGeneration,
            operation: operation
        )
    }

    static func revalidateCurrentAutomaticScopeLeaseIfPresent() throws {
        try withCurrentAutomaticScopeLeaseIfPresent {}
    }

    static func validateRemoteIdentity(
        ownerUserID: UUID,
        shopID: UUID?,
        scope: Task126VerifiedOwnerStoreScope
    ) throws {
        guard ownerUserID == scope.ownerUserID,
              shopID == scope.shopID else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
    }

    static func validate(
        entry: SyncEventOutboxEntry,
        activeOwnerUserID: String,
        activeStoreId: String,
        activeLocalStoreId: String? = nil
    ) -> Task126OwnerStoreGateDecision {
        let owner = activeOwnerUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard entry.ownerUserID == owner else {
            return .blocked(reason: .ownerMismatch)
        }

        let expectedStore = Task126OwnerStoreScope.normalizedStoreId(activeStoreId)
        let entryStore = Task126OwnerStoreScope.normalizedStoreId(entry.storeId)
        guard entryStore == expectedStore else {
            return .blocked(reason: .storeMismatch)
        }

        if let activeLocalStoreId {
            let expectedLocalStore = Task126OwnerStoreScope.normalizedLocalStoreId(
                activeLocalStoreId,
                storeId: expectedStore
            )
            let entryLocalStore = Task126OwnerStoreScope.normalizedLocalStoreId(
                entry.localStoreId,
                storeId: entryStore
            )
            guard entryLocalStore == expectedLocalStore else {
                return .blocked(reason: .localStoreMismatch)
            }
        }

        guard entry.syncProtocolVersion == Task126SyncPolicy.syncProtocolVersion else {
            return .blocked(reason: .schemaMismatch)
        }
        return .allowed
    }
}

nonisolated enum Task126LocalReadDomain: Hashable, Sendable {
    case catalog, sessions, priceHistory
}

/// A short-lived read-only publication for one running cached qualification.
/// UserDefaults supports concurrent reads; the mutable permit has its own lock.
/// Revocation never acquires the store lease or the physical-proof key lock.
nonisolated final class Task126CachedReadPublication: @unchecked Sendable {
    let ownerUserID: UUID
    let defaults: UserDefaults
    let admissionGeneration: UInt64
    private let lock = NSLock()
    private var current = true
    private var published = false

    init(ownerUserID: UUID, defaults: UserDefaults, admissionGeneration: UInt64) {
        self.ownerUserID = ownerUserID
        self.defaults = defaults
        self.admissionGeneration = admissionGeneration
    }

    var isCurrent: Bool {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    @discardableResult
    func revoke() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let withdrewProof = current && published
        current = false
        return withdrewProof
    }

    /// Called only under the store lease; cancellation never takes that lease.
    func publishIfCurrent(_ publish: () -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard current, !Task.isCancelled else { return false }
        let accepted = publish()
        if accepted { published = true }
        return accepted
    }
}

private nonisolated final class Task126AutomaticScopeLeaseStore: @unchecked Sendable {
    enum LocalMutationContainerState {
        case active
        case retired
        case unregistered
    }

    private final class WeakContainerRegistration {
        weak var container: ModelContainer?
        var isRetired: Bool
        let manifest: SyncStoreGenerationManifest?
        var localBodyFence: SyncStoreActiveMutationFence?
        var localBodyFenceProvider: (@Sendable () -> SyncStoreActiveMutationFence?)?
        var invalidateDurableProof: (@Sendable () throws -> Void)?
        var didCommit: (@Sendable (UUID?) -> Void)?
        var localReadProofs: [Task126LocalReadDomain: (generation: UInt64, fence: SyncStoreActiveMutationFence,
            publication: Task126CachedReadPublication?)] = [:]

        init(container: ModelContainer, isRetired: Bool, manifest: SyncStoreGenerationManifest? = nil) {
            self.container = container
            self.isRetired = isRetired
            self.manifest = manifest
        }
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var containerRegistrations: [ObjectIdentifier: WeakContainerRegistration] = [:]

    func withCurrentLease<Result>(
        _ operation: (UInt64) throws -> Result
    ) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try operation(generation)
    }

    func tryWithCurrentLease<Result>(_ operation: (UInt64) -> Result) -> Result? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return operation(generation)
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    func withInvalidatedLease<Result>(
        _ mutation: () throws -> Result
    ) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        return try mutation()
    }

    func withValidatedInvalidatedLease<Result>(
        expectedGeneration: UInt64,
        mutation: () throws -> Result
    ) throws -> Result {
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        guard generation == expectedGeneration else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        generation &+= 1
        return try mutation()
    }

    func withValidatedLease<Result>(
        expectedGeneration: UInt64,
        operation: () throws -> Result
    ) throws -> Result {
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        guard generation == expectedGeneration else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        return try operation()
    }

    func registerActiveContainer(_ container: ModelContainer, manifest: SyncStoreGenerationManifest?) {
        lock.lock()
        defer { lock.unlock() }
        pruneReleasedContainersWithLeaseHeld()
        containerRegistrations[ObjectIdentifier(container)] = WeakContainerRegistration(
            container: container,
            isRetired: false,
            manifest: manifest
        )
    }

    func replaceActiveContainerWithLeaseHeld(
        old: ModelContainer, new: ModelContainer, manifest: SyncStoreGenerationManifest?
    ) {
        pruneReleasedContainersWithLeaseHeld()
        containerRegistrations[ObjectIdentifier(old)] = WeakContainerRegistration(
            container: old,
            isRetired: true
        )
        containerRegistrations[ObjectIdentifier(new)] = WeakContainerRegistration(
            container: new,
            isRetired: false,
            manifest: manifest
        )
    }

    func activeManifestWithLeaseHeld(_ container: ModelContainer) -> SyncStoreGenerationManifest? {
        pruneReleasedContainersWithLeaseHeld()
        guard let registration = containerRegistrations[ObjectIdentifier(container)],
              !registration.isRetired else { return nil }
        return registration.manifest
    }

    func configureLocalBodyFenceWithLeaseHeld(
        _ container: ModelContainer, proven: Bool,
        invalidateDurableProof: (@Sendable () throws -> Void)?,
        didCommit: (@Sendable (UUID?) -> Void)?,
        provider: @escaping @Sendable () -> SyncStoreActiveMutationFence?
    ) {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired else { return }
        registration.localBodyFenceProvider = provider
        registration.invalidateDurableProof = invalidateDurableProof
        registration.didCommit = didCommit
        registration.localBodyFence = proven ? provider() : nil
    }

    func markDurableProofDirtyWithLeaseHeld(_ container: ModelContainer) throws {
        try containerRegistrations[ObjectIdentifier(container)]?.invalidateDurableProof?()
    }

    func hasCurrentLocalBodyProofWithLeaseHeld(_ container: ModelContainer) -> Bool {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired,
              let fence = registration.localBodyFence, let provider = registration.localBodyFenceProvider else { return false }
        return provider() == fence
    }

    func hasCurrentLocalReadProofWithLeaseHeld(
        _ container: ModelContainer, domain: Task126LocalReadDomain, generation: UInt64
    ) -> Bool {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired else { return false }
        let required: [Task126LocalReadDomain] = domain == .priceHistory ? [.catalog, .priceHistory] : [domain]
        guard required.allSatisfy({ registration.localReadProofs[$0]?.generation == generation }),
              let fence = registration.localBodyFenceProvider?() else { return false }
        return required.allSatisfy { requiredDomain in
            guard let proof = registration.localReadProofs[requiredDomain], proof.fence == fence else { return false }
            return proof.publication?.isCurrent ?? true
        }
    }

    func acceptLocalReadProofWithLeaseHeld(_ container: ModelContainer, domain: Task126LocalReadDomain,
                                           generation: UInt64, fence: SyncStoreActiveMutationFence) -> Bool {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired,
              registration.localBodyFenceProvider?() == fence else { return false }
        registration.localReadProofs[domain] = (generation, fence, nil)
        return true
    }

    func acceptCachedLocalReadProofsWithLeaseHeld(_ container: ModelContainer, generation: UInt64,
                                                  fence: SyncStoreActiveMutationFence,
                                                  publication: Task126CachedReadPublication) -> Bool {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired,
              registration.localBodyFenceProvider?() == fence else { return false }
        return publication.publishIfCurrent {
            let domains: [Task126LocalReadDomain] = [.catalog, .sessions, .priceHistory]
            var inserted = false
            for domain in domains {
                // Preserve a current independent proof already obtained by
                // full validation. Only tentative capabilities belong to this permit.
                if let existing = registration.localReadProofs[domain],
                   existing.generation == generation, existing.fence == fence, existing.publication == nil { continue }
                registration.localReadProofs[domain] = (generation, fence, publication)
                inserted = true
            }
            return inserted
        }
    }

    func clearLocalReadProofsWithLeaseHeld(_ container: ModelContainer) {
        containerRegistrations[ObjectIdentifier(container)]?.localReadProofs.removeAll()
    }

    func acceptLocalBodyProofWithLeaseHeld(_ container: ModelContainer, fence: SyncStoreActiveMutationFence) -> Bool {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired,
              registration.localBodyFenceProvider?() == fence else { return false }
        registration.localBodyFence = fence
        return true
    }

    func finishAcceptedLocalWriteWithLeaseHeld(_ container: ModelContainer, ownerUserID: UUID?) {
        guard let registration = containerRegistrations[ObjectIdentifier(container)], !registration.isRetired,
              let previousFence = registration.localBodyFence else { return }
        let currentFence = registration.localBodyFenceProvider?()
        registration.localBodyFence = currentFence
        if currentFence != previousFence {
            registration.didCommit?(ownerUserID)
        }
    }

    func validateLocalMutationContainerWithLeaseHeld(_ container: ModelContainer) throws {
        if localMutationContainerStateWithLeaseHeld(container) == .retired {
            throw Task126OwnerStoreGateError.retiredStoreGeneration
        }
        if activeManifestWithLeaseHeld(container) != nil,
           !hasCurrentLocalBodyProofWithLeaseHeld(container) {
            throw Task126OwnerStoreGateError.bindingMismatch
        }
    }

    func localMutationContainerStateWithLeaseHeld(
        _ container: ModelContainer
    ) -> LocalMutationContainerState {
        pruneReleasedContainersWithLeaseHeld()
        guard let registration = containerRegistrations[ObjectIdentifier(container)] else {
            return .unregistered
        }
        return registration.isRetired ? .retired : .active
    }

    private func pruneReleasedContainersWithLeaseHeld() {
        containerRegistrations = containerRegistrations.filter { $0.value.container != nil }
    }
}

nonisolated enum Task126LegacyStoreRepairDecision: Sendable, Equatable {
    case noRepairNeeded
    case bindDefaultStore
    case reviewRequired
}

nonisolated enum Task126LegacyStoreRepairPolicy {
    static func decision(
        for identity: LocalStoreIdentity,
        hasLocalData: Bool
    ) -> Task126LegacyStoreRepairDecision {
        guard identity.needsLegacyRepair else {
            return .noRepairNeeded
        }
        return hasLocalData ? .reviewRequired : .bindDefaultStore
    }
}

nonisolated struct Task126CacheManifest: Sendable, Equatable {
    var ownerHash: String
    var storeId: String
    var localStoreId: String
    var schemaVersion: Int
    var syncProtocolVersion: Int
    var storeEpoch: Int
    var isActive: Bool
    var isDirty: Bool
    var estimatedBytes: Int

    var privacySafeSnapshot: Task126CacheManifestPrivacySnapshot {
        Task126CacheManifestPrivacySnapshot(
            ownerHashRedacted: "redacted:owner",
            storeIdRedacted: "redacted:store",
            localStoreIdRedacted: "redacted:local-store",
            schemaVersion: schemaVersion,
            syncProtocolVersion: syncProtocolVersion,
            storeEpoch: storeEpoch,
            isActive: isActive,
            isDirty: isDirty,
            estimatedBytes: estimatedBytes
        )
    }

    static func fixture(
        ownerHash: String = "owner-fixture",
        storeId: String,
        isActive: Bool,
        isDirty: Bool,
        estimatedBytes: Int = 1_024
    ) -> Task126CacheManifest {
        Task126CacheManifest(
            ownerHash: ownerHash,
            storeId: storeId,
            localStoreId: "local-\(storeId)",
            schemaVersion: Task126SyncPolicy.localSchemaVersion,
            syncProtocolVersion: Task126SyncPolicy.syncProtocolVersion,
            storeEpoch: Task126SyncPolicy.defaultStoreEpoch,
            isActive: isActive,
            isDirty: isDirty,
            estimatedBytes: estimatedBytes
        )
    }
}

nonisolated struct Task126CacheManifestPrivacySnapshot: Sendable, Equatable, CustomStringConvertible {
    var ownerHashRedacted: String
    var storeIdRedacted: String
    var localStoreIdRedacted: String
    var schemaVersion: Int
    var syncProtocolVersion: Int
    var storeEpoch: Int
    var isActive: Bool
    var isDirty: Bool
    var estimatedBytes: Int

    var description: String {
        "owner=\(ownerHashRedacted);store=\(storeIdRedacted);local=\(localStoreIdRedacted);schema=\(schemaVersion);protocol=\(syncProtocolVersion);epoch=\(storeEpoch);active=\(isActive);dirty=\(isDirty);bytes=\(estimatedBytes)"
    }
}

nonisolated enum Task126CachePolicyReason: String, Sendable, Equatable {
    case inactiveStoreLoaded
    case activeStoreMissing
}

nonisolated enum Task126CachePolicyDecision: Sendable, Equatable {
    case allowed
    case blocked(reason: Task126CachePolicyReason)
}

nonisolated enum Task126InactiveCacheCleanupDecision: Sendable, Equatable {
    case deleteCleanInactive
    case keepDirtyRequiresBackupExport
    case keepActive
}

nonisolated enum Task126CachePolicy {
    static func validateActiveStoreOnly(
        activeStoreId: String,
        loadedManifests: [Task126CacheManifest]
    ) -> Task126CachePolicyDecision {
        let activeStoreId = Task126OwnerStoreScope.normalizedStoreId(activeStoreId)
        guard loadedManifests.contains(where: { $0.storeId == activeStoreId && $0.isActive }) else {
            return .blocked(reason: .activeStoreMissing)
        }
        let inactiveLoaded = loadedManifests.contains { manifest in
            manifest.storeId != activeStoreId && manifest.isActive == false
        }
        return inactiveLoaded ? .blocked(reason: .inactiveStoreLoaded) : .allowed
    }

    static func cleanupDecision(
        for manifest: Task126CacheManifest
    ) -> Task126InactiveCacheCleanupDecision {
        if manifest.isActive {
            return .keepActive
        }
        return manifest.isDirty ? .keepDirtyRequiresBackupExport : .deleteCleanInactive
    }
}
