import Combine
import XCTest
@testable import iOSMerchandiseControl

final class Task119AutomaticArchitectureTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func source(_ relativePath: String) throws -> String {
        let url = repositoryRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testQuietCatalogReviewStillRequiresSyncAndNeverMasksAdditionalWork() {
        let reviews = LocalPendingChangeSnapshot(pendingCatalogChangeCount: 1, staleBaselineCount: 1)
        let input = SyncDecisionInputSnapshot(triggerSource: .remoteSyncEvent, isAuthenticated: true,
            ownerUserID: UUID(), ownerStoreBindingResolution: .matched, accountBindingMatches: true,
            networkStatus: .satisfied, pendingLocalChanges: reviews, pendingOutboxCount: 0,
            requiresBootstrap: false, requiresFullRecovery: false, hasRecoveryDrift: false,
            hasRealtimeEvent: true, isSyncBusy: false, hasStateReadFailure: false, requestsLightReconcile: false)
        XCTAssertTrue(input.hasOnlyStaleCatalogReviews)
        XCTAssertTrue(input.hasPendingLocalChanges)
        XCTAssertEqual(SyncDecisionEngine.decide(input.input), .sequence([.drainEvents, .pushPending, .drainEvents]))
        let additionalWork: [(inout SyncDecisionInputSnapshot) -> Void] = [
            { $0.pendingLocalChanges.pendingCatalogChangeCount += 1 },
            { $0.pendingLocalChanges.pendingProductPriceChangeCount += 1 },
            { $0.pendingLocalChanges.pendingHistorySessionChangeCount += 1 },
            { $0.pendingLocalChanges.blockedCount += 1 },
            { $0.pendingLocalChanges.sentCount += 1 },
            { $0.pendingLocalChanges.isCapped = true },
            { $0.pendingOutboxCount = 1 },
            { $0.hasStateReadFailure = true },
            { $0.requiresBootstrap = true },
            { $0.requiresFullRecovery = true },
            { $0.hasRecoveryDrift = true },
            { $0.isSyncBusy = true }
        ]
        for add in additionalWork {
            var other = input
            add(&other)
            XCTAssertFalse(other.hasOnlyStaleCatalogReviews)
        }
    }

    func testAutomaticCoreSourcesDoNotReferenceManualBoundaryTypes() throws {
        let files = [
            "iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncRuntimeFacade.swift",
            "iOSMerchandiseControl/Sync/Automatic/Composition/AutomaticSyncRuntimeFactory.swift",
            "iOSMerchandiseControl/Sync/SyncOrchestrator.swift",
            "iOSMerchandiseControl/Sync/Automatic/Core/SyncAutomaticRunResult.swift",
            "iOSMerchandiseControl/Sync/Automatic/Decision/SyncDecisionEngine.swift",
            "iOSMerchandiseControl/Sync/Automatic/Decision/SyncDecisionInputProvider.swift",
            "iOSMerchandiseControl/Sync/Automatic/Decision/SyncTrigger.swift",
            "iOSMerchandiseControl/Sync/Automatic/Catalog/SyncCatalogPushModels.swift",
            "iOSMerchandiseControl/Sync/Automatic/ProductPrice/SyncProductPricePushModels.swift",
            "iOSMerchandiseControl/Sync/Automatic/History/SyncHistorySessionPushModels.swift",
            "iOSMerchandiseControl/Sync/Automatic/Outbox/SyncActivityRegistrationModels.swift",
            "iOSMerchandiseControl/Sync/Automatic/Pull/SyncEventIncrementalContracts.swift",
        ]
        let forbiddenPatterns = [
            "SupabaseManual",
            "ManualPush",
            "CompatibilityAdapter",
            "ManualSyncReleaseFactory",
        ]

        for file in files {
            let content = try source(file)
            for pattern in forbiddenPatterns {
                XCTAssertFalse(
                    content.contains(pattern),
                    "\(file) must not reference manual-only boundary symbol \(pattern)"
                )
            }
        }
    }

    func testOptionsAndRootDoNotHardcodeIdleSyncState() throws {
        let files = [
            "iOSMerchandiseControl/ContentView.swift",
            "iOSMerchandiseControl/OptionsView.swift",
        ]

        for file in files {
            let content = try source(file)
            XCTAssertFalse(
                content.contains("CloudSyncProgressState.idle()"),
                "\(file) should observe real SyncStateStore state instead of hardcoding idle progress"
            )
        }
    }

    func testTask119UsesDedicatedScannerOwnershipFiles() throws {
        let sharedScanner = repositoryRoot.appendingPathComponent("tools/agent/lib/sync_architecture_scans.py")
        let taskScanner = repositoryRoot.appendingPathComponent("tools/agent/lib/task119_scans.py")

        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedScanner.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: taskScanner.path))
    }

    func testAutomaticRuntimeUsesDedicatedEngineSingleFlightAndCancellationPolicy() throws {
        let engineURL = repositoryRoot.appendingPathComponent("iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncEngine.swift")
        let singleFlightURL = repositoryRoot.appendingPathComponent("iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncSingleFlight.swift")
        let cancellationURL = repositoryRoot.appendingPathComponent("iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncCancellationPolicy.swift")

        XCTAssertTrue(FileManager.default.fileExists(atPath: engineURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: singleFlightURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cancellationURL.path))

        let engine = try String(contentsOf: engineURL, encoding: .utf8)
        let runtime = try source("iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncRuntimeFacade.swift")

        XCTAssertFalse(engine.contains("@MainActor"), "AutomaticSyncEngine must keep non-UI work off MainActor")
        XCTAssertFalse(runtime.contains("activeTask"), "SyncAutomaticRuntime facade must not own placeholder single-flight state")
        XCTAssertTrue(engine.contains("AutomaticSyncSingleFlight"))
        XCTAssertTrue(engine.contains("AutomaticSyncCancellationPolicy"))
    }

    func testTask072DeviceAuthorizationGateCoversAutomaticManualAndBackgroundSync() throws {
        let registration = try source("iOSMerchandiseControl/ShopDeviceRegistrationService.swift")
        let runtime = try source("iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncRuntimeFacade.swift")
        let factory = try source("iOSMerchandiseControl/Sync/Manual/SupabaseManualSyncReleaseFactory.swift")
        let background = try source("iOSMerchandiseControl/Sync/Automatic/Background/SyncBackgroundTaskScheduler.swift")
        let orchestrator = try source("iOSMerchandiseControl/Sync/SyncOrchestrator.swift")

        XCTAssertTrue(registration.contains("shop_device_status_current_owner"))
        XCTAssertTrue(registration.contains("ensureActiveForCloudWrite"))
        XCTAssertTrue(registration.contains("network_error"))
        XCTAssertTrue(runtime.contains("deviceAuthorization"))
        XCTAssertTrue(runtime.contains(".blocked(.deviceNotActive)"))
        XCTAssertTrue(factory.contains("DeviceGuardedManualCatalogPushProvider"))
        XCTAssertTrue(factory.contains("DeviceGuardedManualHistorySessionProvider"))
        XCTAssertTrue(background.contains("blocked_device_status"))
        XCTAssertTrue(orchestrator.contains("deviceBlocked"))
    }

    func testHostedXCTestDoesNotRegisterOrScheduleProductionBackgroundSync() throws {
        let app = try source("iOSMerchandiseControl/iOSMerchandiseControlApp.swift")
        guard let registration = app.range(
            of: "SyncBackgroundTaskScheduler.shared.register()"
        ) else {
            return XCTFail("Production background registration was not found.")
        }
        let guardPrefix = app[..<registration.lowerBound].suffix(900)
        XCTAssertTrue(
            guardPrefix.contains("let shouldScheduleBackground = !Self.isRunningHostedXCTest")
                && guardPrefix.contains("let ordinaryRoot = shouldScheduleBackground")
                && guardPrefix.contains("if ordinaryRoot { "),
            "Hosted XCTest must not inherit a pending production BGTask lifecycle."
        )
        XCTAssertTrue(app.contains("if ordinaryRoot, controller.loadFailureCode == nil {\n"
            + "                SyncBackgroundTaskScheduler.shared.schedule(reason: .appLaunch)"))
    }

    func testBackgroundSchedulerFailsClosedBeforeRegistration() throws {
        let scheduler = try source(
            "iOSMerchandiseControl/Sync/Automatic/Background/SyncBackgroundTaskScheduler.swift"
        )
        guard let scheduleStart = scheduler.range(
            of: "func schedule(reason: SyncBackgroundScheduleReason)"
        ),
        let requestStart = scheduler.range(
            of: "let request = BGAppRefreshTaskRequest",
            range: scheduleStart.upperBound..<scheduler.endIndex
        ) else {
            return XCTFail("Background scheduling implementation was not found.")
        }
        let preflight = String(
            scheduler[scheduleStart.lowerBound..<requestStart.lowerBound]
        )

        XCTAssertTrue(preflight.contains("guard isRegistered else"))
        XCTAssertTrue(preflight.contains("reason.rawValue"))
        XCTAssertTrue(preflight.contains("sync.runtime.background.lastScheduleReason"))
        XCTAssertTrue(preflight.contains("sync.runtime.background.lastScheduleFailedAt"))
        XCTAssertTrue(preflight.contains("sync.runtime.background.lastScheduleSucceeded"))
        XCTAssertTrue(preflight.contains("background_not_registered"))
        XCTAssertTrue(preflight.contains("sync.runtime.background.lastScheduleError"))
        XCTAssertTrue(preflight.contains("return"))
    }

    func testSingleFlightStaysClosedDuringCooperativeCancellation() async {
        let singleFlight = AutomaticSyncSingleFlight()

        let didBeginFirstRun = await singleFlight.begin()
        XCTAssertTrue(didBeginFirstRun)
        await singleFlight.cancel()
        let isRunningAfterCancel = await singleFlight.isRunning
        XCTAssertTrue(isRunningAfterCancel)
        let didBeginSecondRunDuringCancel = await singleFlight.begin()
        XCTAssertFalse(didBeginSecondRunDuringCancel)

        await singleFlight.finish()
        let isRunningAfterFinish = await singleFlight.isRunning
        XCTAssertFalse(isRunningAfterFinish)
        let didBeginAfterFinish = await singleFlight.begin()
        XCTAssertTrue(didBeginAfterFinish)
        await singleFlight.finish()
    }

    func testCancellationPolicyInvalidatesExistingToken() async throws {
        let policy = AutomaticSyncCancellationPolicy()
        let token = await policy.makeToken()

        do {
            try await policy.checkCancellation(token: token)
        } catch {
            XCTFail("Unexpected cancellation before token invalidation: \(error)")
        }
        await policy.requestCancellation()

        do {
            try await policy.checkCancellation(token: token)
            XCTFail("Expected cancellation after token invalidation")
        } catch is CancellationError {
            // Expected.
        }
    }

    func testAutomaticEngineCancelDoesNotOpenSecondFlightBeforeFirstSettles() async {
        let provider = Task119BlockingCatalogProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: provider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            activityRegistrationProvider: nil,
            defaults: UserDefaults(suiteName: "Task119-\(UUID().uuidString)")!
        )
        let owner = UUID()

        let firstRun = Task {
            await engine.run(action: .pushPending, source: .localMutation, ownerUserID: owner)
        }
        await provider.waitUntilFirstRunStarted()

        await engine.cancel()
        let secondRun = await engine.run(action: .pushPending, source: .localMutation, ownerUserID: owner)
        XCTAssertEqual(secondRun.status, .busy)
        let providerCallCount = await provider.callCount()
        XCTAssertEqual(providerCallCount, 1)

        await provider.releaseFirstRun()
        let firstResult = await firstRun.value
        XCTAssertEqual(firstResult.status, .cancelled)
        let engineIsRunning = await engine.isRunning()
        XCTAssertFalse(engineIsRunning)
    }

    func testStaleGenerationAdmissionRejectsAllProvidersBeforeMutation() async {
        let owner = UUID()
        let provider = await Task119CountingCatalogProvider()
        let staleEngine = AutomaticSyncEngine(
            catalogPushProvider: provider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            activityRegistrationProvider: nil,
            runAdmissionValidator: {
                throw SyncStoreGenerationError.staleGenerationLease
            }
        )

        let staleResult = await staleEngine.run(
            action: .pushPending,
            source: .rootForeground,
            ownerUserID: owner
        )
        let staleCallCount = await provider.callCount
        XCTAssertEqual(staleResult.status, .failed)
        XCTAssertEqual(staleCallCount, 0)

        let currentEngine = AutomaticSyncEngine(
            catalogPushProvider: provider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            activityRegistrationProvider: nil,
            runAdmissionValidator: {}
        )
        let currentResult = await currentEngine.run(
            action: .pushPending,
            source: .rootForeground,
            ownerUserID: owner
        )
        let currentCallCount = await provider.callCount
        XCTAssertEqual(currentResult.status, .success)
        XCTAssertEqual(currentCallCount, 1)
    }

    func testOutboxOnlyPushDrainsWithoutFreshEntityMutation() async {
        let owner = UUID()
        let outbox = await Task139OutboxOnlyRegistrationProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            activityRegistrationProvider: outbox,
            defaults: UserDefaults(suiteName: "Task139OutboxOnly-\(UUID().uuidString)")!
        )

        let result = await engine.run(
            action: .pushPending,
            source: .localMutation,
            ownerUserID: owner
        )

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.didWork)
        let registerCallCount = await outbox.registerCallCount
        XCTAssertEqual(registerCallCount, 1)
    }

    func testAtomicRecoveryStopsPlanBeforeProvidersCapturedFromPriorGeneration() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(
            owner: owner,
            prefix: "Task139GenerationBoundary"
        )
        let recovery = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let catalog = await Task119CountingCatalogProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: catalog,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            recoverySnapshotPullProvider: recovery,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(
            action: .sequence([.fullRecovery, .pushPending]),
            source: .rootForeground,
            ownerUserID: owner
        )
        let recoveryCalls = await recovery.callCount
        let catalogCalls = await catalog.callCount
        XCTAssertEqual(result.status, .success)
        XCTAssertEqual(recoveryCalls, 1)
        XCTAssertEqual(catalogCalls, 0)
    }

    func testAutomaticEngineExplicitRetryRunsVerifiedRecoveryWhenGapPersists() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task132GapRecovery")
        defaults.set("stale_failure", forKey: "sync.runtime.automatic.lastError")
        let incrementalProvider = await Task132RecoveryRequiredIncrementalProvider(
            reason: "sync_event_missing_entity_ids"
        )
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(action: .requestRecovery, source: .releaseCard, ownerUserID: owner)
        let recoveryCallCount = await recoveryProvider.callCount
        let forcedReconcileFlags = await incrementalProvider.forceLightReconcileFlags()

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.didWork)
        XCTAssertEqual(recoveryCallCount, 1)
        XCTAssertEqual(forcedReconcileFlags, [true])
        XCTAssertEqual(
            defaults.string(forKey: "sync.runtime.automatic.recovery.lastOutcome"),
            "completed"
        )
        XCTAssertNil(defaults.object(forKey: "sync.runtime.automatic.recovery.requestedAt"))
        XCTAssertNil(defaults.string(forKey: "sync.runtime.automatic.recovery.requestedReason"))
        XCTAssertNil(defaults.string(forKey: "sync.runtime.automatic.lastError"))
        XCTAssertFalse(defaults.bool(forKey: "sync.runtime.incremental.requiresFullRecovery"))
    }

    func testAutomaticEngineExplicitGapRecoveryFailsClosedWhenSnapshotProviderIsMissing() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task132GapFailure")
        let incrementalProvider = await Task132RecoveryRequiredIncrementalProvider(
            reason: "sync_event_missing_remote"
        )
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            recoverySnapshotPullProvider: nil,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(
            action: .requestRecovery,
            source: .releaseCard,
            ownerUserID: owner
        )

        XCTAssertEqual(result.status, .failed)
        XCTAssertNotEqual(result.status, .success)
        XCTAssertNotEqual(result.status, .noWork)
        XCTAssertEqual(
            defaults.string(forKey: "sync.runtime.automatic.recovery.requestedReason"),
            "sync_event_missing_remote"
        )
        XCTAssertNotNil(defaults.string(forKey: "sync.runtime.automatic.lastError"))
    }

    func testAutomaticEngineTreatsCompletedNoChangeDrainAsUnverifiedNoWork() async {
        let incrementalProvider = Task136NoWorkIncrementalProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            activityRegistrationProvider: nil,
            defaults: UserDefaults(suiteName: "Task136-\(UUID().uuidString)")!
        )

        let result = await engine.run(action: .drainEvents, source: .rootForeground, ownerUserID: UUID())

        XCTAssertEqual(result.status, .noWork)
        XCTAssertFalse(result.didWork)
        XCTAssertFalse(result.verifiedConvergence)
    }

    func testTask132DAutomaticEngineRunsSnapshotRecoveryForBootstrapAction() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task132DBootstrap")
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(action: .bootstrap, source: .rootForeground, ownerUserID: owner)
        let recoveryCallCount = await recoveryProvider.callCount

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.didWork)
        XCTAssertEqual(recoveryCallCount, 1)
    }

    func testTask132DAutomaticEngineRunsSnapshotRecoveryForFullRecoveryAction() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task132DFullRecovery")
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(action: .fullRecovery, source: .rootForeground, ownerUserID: owner)
        let recoveryCallCount = await recoveryProvider.callCount

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.didWork)
        XCTAssertEqual(recoveryCallCount, 1)
    }

    func testTask132DOrchestratorSchedulesRecoveryActionsThroughRuntime() throws {
        let orchestrator = try source("iOSMerchandiseControl/Sync/SyncOrchestrator.swift")

        XCTAssertTrue(orchestrator.contains("scheduled_bootstrap_recovery_via_sync_runtime"))
        XCTAssertTrue(orchestrator.contains("scheduled_full_recovery_via_sync_runtime"))
        XCTAssertFalse(orchestrator.contains("blocked_bootstrap_requires_explicit_context"))
        XCTAssertFalse(orchestrator.contains("blocked_full_recovery_requires_explicit_context"))
    }

    func testAutomaticEngineRequestRecoveryRunsAtomicSnapshotWhenReconcileIsUnverified() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task132RequestRecovery")
        defaults.set("stale_failure", forKey: "sync.runtime.automatic.lastError")
        defaults.set("sync_event_missing_entity_ids", forKey: "sync.runtime.automatic.recovery.requestedReason")
        let incrementalProvider = await Task119CleanForcedReconcileProvider(watermark: 12)
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(action: .requestRecovery, source: .releaseCard, ownerUserID: owner)
        let forcedReconcileFlags = await incrementalProvider.forceLightReconcileFlags()
        let recoveryCallCount = await recoveryProvider.callCount

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.didWork)
        XCTAssertTrue(result.verifiedConvergence)
        XCTAssertEqual(forcedReconcileFlags, [true])
        XCTAssertEqual(recoveryCallCount, 1)
        XCTAssertEqual(
            defaults.string(forKey: "sync.runtime.automatic.recovery.lastOutcome"),
            "completed"
        )
        XCTAssertNil(defaults.string(forKey: "sync.runtime.automatic.recovery.requestedReason"))
        XCTAssertNil(defaults.string(forKey: "sync.runtime.automatic.lastError"))
    }

    func testAutomaticRequestRecoveryWithoutUserTriggerStaysRecoveryRequired() async {
        let defaults = UserDefaults(suiteName: "Task132RequestMissing-\(UUID().uuidString)")!
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(
            action: .requestRecovery,
            source: .rootForeground,
            ownerUserID: UUID()
        )
        let recoveryCallCount = await recoveryProvider.callCount

        XCTAssertEqual(result.status, .recoveryRequired)
        XCTAssertNotEqual(result.status, .success)
        XCTAssertNotEqual(result.status, .noWork)
        XCTAssertEqual(recoveryCallCount, 0)
        XCTAssertNil(defaults.string(forKey: "sync.runtime.automatic.lastError"))
    }

    func testAutomaticEngineExplicitRecoveryFailsClosedWithoutIncrementalProvider() async {
        let defaults = UserDefaults(suiteName: "Task132ExplicitMissing-\(UUID().uuidString)")!
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(
            action: .requestRecovery,
            source: .releaseCard,
            ownerUserID: UUID()
        )
        let recoveryCallCount = await recoveryProvider.callCount

        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(recoveryCallCount, 0)
        XCTAssertNotNil(defaults.string(forKey: "sync.runtime.automatic.lastError"))
    }

    func testAutomaticEngineNormalGapStopsSnapshotAndPrecomputedPush() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task132RecoveryPlanAbort")
        let incrementalProvider = await Task132RecoveryRequiredIncrementalProvider(
            reason: "canonical_drift_detected"
        )
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let catalogProvider = await Task119CountingCatalogProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: catalogProvider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let result = await engine.run(
            action: .sequence([.lightReconcile, .pushPending, .drainEvents]),
            source: .rootForeground,
            ownerUserID: owner
        )
        let catalogCallCount = await catalogProvider.callCount
        let recoveryCallCount = await recoveryProvider.callCount
        let forcedReconcileFlags = await incrementalProvider.forceLightReconcileFlags()

        XCTAssertEqual(result.status, .recoveryRequired)
        XCTAssertFalse(result.didWork)
        XCTAssertEqual(recoveryCallCount, 0)
        XCTAssertEqual(catalogCallCount, 0)
        XCTAssertEqual(forcedReconcileFlags, [true])
        XCTAssertEqual(
            defaults.string(forKey: "sync.runtime.automatic.recovery.requestedReason"),
            "canonical_drift_detected"
        )
    }

    func testExplicitRetryPushesPendingThenRunsVerifiedSnapshotWhenGapPersists() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task139PendingRecoveryRetry")
        let incrementalProvider = await Task132RecoveryRequiredIncrementalProvider(
            reason: "sync_event_missing_entity_ids"
        )
        let recoveryProvider = await Task132SnapshotRecoveryProvider(defaults: defaults)
        let catalogProvider = await Task119CountingCatalogProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: catalogProvider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            recoverySnapshotPullProvider: recoveryProvider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let pendingPlan = SyncAction.sequence([.lightReconcile, .pushPending, .drainEvents])
        let retryAction = await MainActor.run {
            SyncOrchestrator.explicitRecoveryAction(afterGates: pendingPlan)
        }
        let result = await engine.run(
            action: retryAction,
            source: .releaseCard,
            ownerUserID: owner
        )
        let catalogCallCount = await catalogProvider.callCount
        let recoveryCallCount = await recoveryProvider.callCount

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.didWork)
        XCTAssertEqual(catalogCallCount, 1)
        XCTAssertEqual(recoveryCallCount, 1)
    }

    @MainActor
    func testRecoveryRequiredUsesExplicitRetryAndBoundedSafeAutomaticResumeSources() {
        XCTAssertEqual(
            SyncOrchestrator.retryTriggerSource(for: .recoveryRequired),
            .releaseCard
        )
        XCTAssertEqual(
            SyncOrchestrator.retryTriggerSource(for: .failed),
            .rootForeground
        )
        XCTAssertTrue(SyncOrchestrator.shouldPreserveRecoveryRequired(
            phase: .recoveryRequired,
            source: .foregroundPoll
        ))
        XCTAssertFalse(SyncOrchestrator.shouldPreserveRecoveryRequired(
            phase: .recoveryRequired,
            source: .releaseCard
        ))
        XCTAssertTrue(SyncOrchestrator.allowsAutomaticRecoveryResume(
            source: .rootForeground,
            hasDecodableJournal: true
        ))
        XCTAssertTrue(SyncOrchestrator.allowsAutomaticRecoveryResume(
            source: .networkReconnect,
            hasDecodableJournal: true
        ))
        XCTAssertFalse(SyncOrchestrator.allowsAutomaticRecoveryResume(
            source: .foregroundPoll,
            hasDecodableJournal: true
        ))
        XCTAssertFalse(SyncOrchestrator.allowsAutomaticRecoveryResume(
            source: .rootForeground,
            hasDecodableJournal: false
        ))
        XCTAssertEqual(
            SyncOrchestrator.explicitRecoveryAction(afterGates: .noOp),
            .requestRecovery
        )
        XCTAssertEqual(
            SyncOrchestrator.explicitRecoveryAction(
                afterGates: .blocked(.networkUnavailable)
            ),
            .blocked(.networkUnavailable)
        )
        XCTAssertEqual(
            SyncOrchestrator.explicitRecoveryAction(afterGates: .retryAfterBusy),
            .retryAfterBusy
        )
        let pendingPlan = SyncAction.sequence([
            .lightReconcile,
            .pushPending,
            .drainEvents
        ])
        XCTAssertEqual(
            SyncOrchestrator.explicitRecoveryAction(afterGates: pendingPlan),
            .sequence([.pushPending, .requestRecovery])
        )
        XCTAssertEqual(
            SyncOrchestrator.explicitRecoveryAction(afterGates: .pushPending),
            .sequence([.pushPending, .requestRecovery])
        )
        XCTAssertEqual(
            SyncOrchestrator.preferredDeferredSource(
                current: .releaseCard,
                incoming: .networkReconnect
            ),
            .releaseCard
        )
        XCTAssertEqual(
            SyncOrchestrator.preferredDeferredSource(
                current: .foregroundPoll,
                incoming: .releaseCard
            ),
            .releaseCard
        )
    }

    func testExplicitPendingRetryRunsForcedReconcileBeforeSuccess() async {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(
            owner: owner,
            prefix: "Task139PendingRecoveryForcedReconcile"
        )
        let incrementalProvider = await Task119CleanForcedReconcileProvider(watermark: 139)
        let catalogProvider = await Task119CountingCatalogProvider()
        let engine = AutomaticSyncEngine(
            catalogPushProvider: catalogProvider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incrementalProvider,
            recoverySnapshotPullProvider: nil,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let retryAction = await MainActor.run {
            SyncOrchestrator.explicitRecoveryAction(afterGates: .pushPending)
        }
        let result = await engine.run(
            action: retryAction,
            source: .releaseCard,
            ownerUserID: owner
        )
        let forcedFlags = await incrementalProvider.forceLightReconcileFlags()
        let catalogCallCount = await catalogProvider.callCount

        XCTAssertEqual(retryAction, .sequence([.pushPending, .requestRecovery]))
        XCTAssertEqual(result.status, .failed)
        XCTAssertFalse(result.didWork)
        XCTAssertEqual(catalogCallCount, 1)
        XCTAssertEqual(forcedFlags, [true])
    }

    func testCancellationAfterDurableRecoveryCompletionReturnsVerifiedSuccess() async throws {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(
            owner: owner,
            prefix: "Task139TerminalCancelEngine"
        )
        let provider = await Task132SnapshotRecoveryProvider(
            defaults: defaults,
            pauseAfterCompletion: true
        )
        let engine = AutomaticSyncEngine(
            catalogPushProvider: nil,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            recoverySnapshotPullProvider: provider,
            activityRegistrationProvider: nil,
            defaults: defaults
        )

        let run = Task {
            await engine.run(
                action: .fullRecovery,
                source: .releaseCard,
                ownerUserID: owner
            )
        }
        await provider.waitUntilDurablyCompleted()
        await engine.cancel()
        await provider.releaseAfterDurableCompletion()
        let result = await run.value

        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.verifiedConvergence)
        XCTAssertFalse(AccountBindingStore(defaults: defaults).hasPendingReplacementJournal)
    }

    @MainActor
    func testSameScopeJournalAdmitsOnlyExactPushThenRecoveryThroughFacade() async throws {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(
            owner: owner,
            prefix: "Task139SameScopeFacade"
        )
        let scope = try Task126OwnerStoreGate.captureAutomaticScope(
            ownerUserID: owner,
            defaults: defaults
        )
        let bindingStore = AccountBindingStore(defaults: defaults)
        XCTAssertTrue(bindingStore.beginSameScopeRecovery(
            accountHash: scope.accountHash,
            storeIdentity: scope.storeIdentity,
            reason: "sync_event_missing_entity_ids",
            deviceIdentityHash: scope.deviceIdentityHash
        ))
        let catalog = Task119CountingCatalogProvider()
        let incremental = Task119CleanForcedReconcileProvider(watermark: 139)
        let facade = AutomaticSyncRuntimeFacade(
            authViewModel: SupabaseAuthViewModel(authService: nil),
            catalogPushProvider: catalog,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: incremental,
            recoverySnapshotPullProvider: nil,
            activityRegistrationProvider: nil,
            defaults: defaults,
            authenticatedOwnerProvider: { owner }
        )

        let rejected = await facade.run(
            action: .sequence([.requestRecovery, .pushPending]),
            source: .releaseCard
        )
        let callsAfterRejected = catalog.callCount
        XCTAssertEqual(rejected.status, .recoveryRequired)
        XCTAssertEqual(callsAfterRejected, 0)

        let admitted = await facade.run(
            action: .sequence([.pushPending, .requestRecovery]),
            source: .releaseCard
        )
        let callsAfterAdmitted = catalog.callCount
        XCTAssertEqual(admitted.status, .failed)
        XCTAssertEqual(callsAfterAdmitted, 1)
        XCTAssertTrue(bindingStore.hasPendingReplacementJournal)
    }

    @MainActor
    func testBusyRecoveryRetryIsBoundedAndKeepsRecoveryLatch() async {
        let suiteName = "Task139BusyRetryBounded-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let stateStore = SyncStateStore(defaults: defaults, keyPrefix: "task139.busyRetry")
        stateStore.recordRunResult(.recoveryRequired())
        let runtime = Task139AlwaysBusyRuntime()
        let orchestrator = SyncOrchestrator(
            automaticRuntime: runtime,
            authViewModel: SupabaseAuthViewModel(authService: nil),
            activityCenter: ForegroundCloudWorkflowActivityCenter(),
            syncEventSignalWatcher: nil,
            stateStore: stateStore,
            decisionInputProvider: Task119NoOpDecisionInputProvider(),
            backgroundScheduler: SyncNoopBackgroundTaskScheduler(),
            maximumForegroundBusyRetryAttempts: 2,
            foregroundRetryDelay: { _ in await Task.yield() }
        )

        orchestrator.retryRootActionIfPossible()
        for _ in 0..<200 where runtime.runCount < 3 || stateStore.state.lastOutcome != .failed {
            await Task.yield()
        }

        XCTAssertEqual(runtime.runCount, 3)
        XCTAssertEqual(stateStore.state.phase, .recoveryRequired)
        XCTAssertEqual(stateStore.state.lastOutcome, .failed)
        XCTAssertNil(defaults.object(forKey: "task139.busyRetry.lastRunObservation.v1"))
        XCTAssertEqual(defaults.string(forKey: "task139.busyRetry.lastRunStatus"), "failed")
        let legacyBefore = defaults.dictionaryRepresentation() as NSDictionary
        let relaunched = SyncStateStore(defaults: defaults, keyPrefix: "task139.busyRetry")
        XCTAssertEqual(relaunched.state.phase, .recoveryRequired)
        // Raw busy-exhaustion history does not certify the current owner's outcome.
        XCTAssertNil(relaunched.state.lastOutcome)
        XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, legacyBefore)
    }

    @MainActor
    func testOrchestratorPreservesRecoveryPhaseUntilExplicitRetryCTA() async throws {
        let fixture = try await makeStableBlockedManualRecoveryFixture(keyPrefix: "task139.orchestrator")
        let defaults = fixture.defaults
        let stateStore = fixture.state
        let completed = expectation(description: "The manual CTA completes a fresh actual atomic recovery")
        let runtime = Task119RecordingRuntime(underlyingRuntime: fixture.runtime,
            didComplete: { completed.fulfill() })
        let decisionProvider = Task119NoOpDecisionInputProvider()
        let orchestrator = SyncOrchestrator(
            automaticRuntime: runtime,
            authViewModel: fixture.authViewModel,
            activityCenter: ForegroundCloudWorkflowActivityCenter(),
            syncEventSignalWatcher: nil,
            stateStore: stateStore,
            storeGenerationController: fixture.controller,
            storeGenerationLease: fixture.controller.captureLease(for: fixture.controller.modelContainer),
            defaults: defaults,
            decisionInputProvider: decisionProvider,
            backgroundScheduler: SyncNoopBackgroundTaskScheduler()
        )
        defer { orchestrator.stop() }

        orchestrator.submitForegroundTrigger(
            source: .foregroundPoll,
            forceIncremental: true
        )
        let callCountBeforeRetry = decisionProvider.callCount

        XCTAssertEqual(stateStore.state.phase, .recoveryRequired)
        XCTAssertTrue(runtime.actions.isEmpty)
        XCTAssertEqual(callCountBeforeRetry, 0)
        let journal = try XCTUnwrap(stateStore.pendingRecoveryJournal)
        let identity = SyncOrchestrator.automaticRecoveryResumeIdentity(for: journal)
        XCTAssertEqual(stateStore.automaticRecoveryAttemptEligibility(identity: identity), .exhausted)
        orchestrator.submitForegroundTrigger(source: .rootForeground, forceIncremental: true)
        XCTAssertTrue(runtime.actions.isEmpty)
        XCTAssertEqual(decisionProvider.callCount, 0)
        XCTAssertNotNil(stateStore.pendingRecoveryJournal)

        orchestrator.retryRootActionIfPossible()
        await fulfillment(of: [completed], timeout: 2)
        for _ in 0..<100 where runtime.actions.isEmpty {
            await Task.yield()
        }
        let callCountAfterRetry = decisionProvider.callCount

        XCTAssertEqual(runtime.actions, [.requestRecovery])
        XCTAssertEqual(runtime.sources, [.releaseCard])
        XCTAssertEqual(callCountAfterRetry, 1)
        XCTAssertEqual(stateStore.state.phase, .idle)
        XCTAssertNil(stateStore.pendingRecoveryJournal)
        let actual = try XCTUnwrap(runtime.results.last)
        let origin = try XCTUnwrap(actual.verifiedFinalization)
        XCTAssertTrue(actual.verifiedConvergence)
        XCTAssertEqual(origin.generationID, fixture.controller.activeManifest?.generationID)
        XCTAssertNotNil(stateStore.state.lastVerifiedAt)
    }

    @MainActor
    func testForcedForegroundSafetyCheckUpgradesOnlyNoOpToLightReconcile() async throws {
        let fixture = try await makeQualifiedSyncStateFixture(includesAuth: true)
        let defaults = fixture.defaults
        let stateStore = SyncStateStore(defaults: defaults, keyPrefix: "task139.forcedForeground",
            storeGenerationController: fixture.controller)
        stateStore.recordRunResult(fixture.result)
        let runtime = Task119RecordingRuntime()
        let orchestrator = SyncOrchestrator(
            automaticRuntime: runtime,
            authViewModel: try XCTUnwrap(fixture.authViewModel),
            activityCenter: ForegroundCloudWorkflowActivityCenter(),
            syncEventSignalWatcher: nil,
            stateStore: stateStore,
            storeGenerationController: fixture.controller,
            storeGenerationLease: fixture.controller.captureLease(for: fixture.controller.modelContainer),
            defaults: defaults,
            decisionInputProvider: Task119NoOpDecisionInputProvider(),
            backgroundScheduler: SyncNoopBackgroundTaskScheduler()
        )

        orchestrator.submitForegroundTrigger(
            source: .foregroundPoll,
            forceIncremental: true
        )
        for _ in 0..<100 where runtime.actions.isEmpty {
            await Task.yield()
        }

        XCTAssertEqual(runtime.actions, [.lightReconcile])
        XCTAssertEqual(runtime.sources, [.foregroundPoll])
    }

    @MainActor
    func testExplicitRecoveryCancellationPreservesPhaseAcrossRelaunch() async {
        let suiteName = "Task139OrchestratorCancel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let stateStore = SyncStateStore(defaults: defaults, keyPrefix: "task139.cancel")
        stateStore.recordRunResult(.recoveryRequired())
        let runtime = Task119BlockingRecoveryRuntime()
        let orchestrator = SyncOrchestrator(
            automaticRuntime: runtime,
            authViewModel: SupabaseAuthViewModel(authService: nil),
            activityCenter: ForegroundCloudWorkflowActivityCenter(),
            syncEventSignalWatcher: nil,
            stateStore: stateStore,
            decisionInputProvider: Task119NoOpDecisionInputProvider(),
            backgroundScheduler: SyncNoopBackgroundTaskScheduler()
        )

        orchestrator.retryRootActionIfPossible()
        for _ in 0..<100 where !runtime.hasStarted {
            await Task.yield()
        }
        XCTAssertTrue(runtime.hasStarted)
        XCTAssertEqual(stateStore.state.phase, .reconciling)

        orchestrator.cancelForegroundCheck()
        await Task.yield()

        XCTAssertEqual(stateStore.state.phase, .recoveryRequired)
        XCTAssertEqual(stateStore.state.lastOutcome, .cancelled)
        XCTAssertNil(defaults.object(forKey: "task139.cancel.lastRunObservation.v1"))
        XCTAssertEqual(defaults.string(forKey: "task139.cancel.lastRunStatus"), "cancelled")
        let legacyBefore = defaults.dictionaryRepresentation() as NSDictionary
        let relaunched = SyncStateStore(defaults: defaults, keyPrefix: "task139.cancel")
        XCTAssertEqual(relaunched.state.phase, .recoveryRequired)
        // The recovery phase survives; raw cancellation has no scoped current authority.
        XCTAssertNil(relaunched.state.lastOutcome)
        XCTAssertEqual(defaults.dictionaryRepresentation() as NSDictionary, legacyBefore)
    }

    @MainActor
    func testOrchestratorAcceptsVerifiedTerminalCommitAfterOuterCancellation() async throws {
        let fixture = try await makeQualifiedSyncStateFixture(includesAuth: true)
        let defaults = fixture.defaults
        let stateStore = SyncStateStore(
            defaults: defaults,
            keyPrefix: "task139.terminalCancel",
            storeGenerationController: fixture.controller
        )
        stateStore.recordRunResult(.recoveryRequired())
        let runtime = Task139CommittedAfterCancelRuntime(verifiedResult: fixture.result)
        let orchestrator = SyncOrchestrator(
            automaticRuntime: runtime,
            authViewModel: try XCTUnwrap(fixture.authViewModel),
            activityCenter: ForegroundCloudWorkflowActivityCenter(),
            syncEventSignalWatcher: nil,
            stateStore: stateStore,
            storeGenerationController: fixture.controller,
            storeGenerationLease: fixture.controller.captureLease(for: fixture.controller.modelContainer),
            defaults: defaults,
            decisionInputProvider: Task119NoOpDecisionInputProvider(),
            backgroundScheduler: SyncNoopBackgroundTaskScheduler()
        )

        orchestrator.retryRootActionIfPossible()
        for _ in 0..<100 where !runtime.hasStarted {
            await Task.yield()
        }
        orchestrator.cancelForegroundCheck()
        XCTAssertEqual(stateStore.state.phase, .recoveryRequired)
        runtime.finishDurableCommit()
        for _ in 0..<100 where stateStore.state.phase != .idle {
            await Task.yield()
        }

        XCTAssertEqual(stateStore.state.phase, .idle)
        XCTAssertEqual(stateStore.state.lastOutcome, .succeeded)
        let relaunched = SyncStateStore(
            defaults: defaults,
            keyPrefix: "task139.terminalCancel",
            storeGenerationController: fixture.controller
        )
        XCTAssertEqual(relaunched.state.phase, .idle)
        XCTAssertEqual(relaunched.state.lastOutcome, .succeeded)
    }

    @MainActor
    func testImmediateRetryAfterCancellationRunsWhenCancelledFlightFinishes() async throws {
        let fixture = try await makeQualifiedSyncStateFixture(includesAuth: true)
        let defaults = fixture.defaults
        let stateStore = SyncStateStore(defaults: defaults, keyPrefix: "task139.cancelRetry",
            storeGenerationController: fixture.controller)
        stateStore.recordRunResult(.recoveryRequired())
        let runtime = Task119DelayedCancellationRecoveryRuntime(freshResult: fixture.freshResult)
        let decisionProvider = Task119NoOpDecisionInputProvider()
        let orchestrator = SyncOrchestrator(
            automaticRuntime: runtime,
            authViewModel: try XCTUnwrap(fixture.authViewModel),
            activityCenter: ForegroundCloudWorkflowActivityCenter(),
            syncEventSignalWatcher: nil,
            stateStore: stateStore,
            storeGenerationController: fixture.controller,
            storeGenerationLease: fixture.controller.captureLease(for: fixture.controller.modelContainer),
            defaults: defaults,
            decisionInputProvider: decisionProvider,
            backgroundScheduler: SyncNoopBackgroundTaskScheduler()
        )

        addStoreFixtureCleanup {
            orchestrator.stop()
            runtime.finishCancellation()
            await runtime.cancelAndWait()
        }
        let freshCompleted = expectation(description: "The second real atomic recovery has completed")
        let published = expectation(description: "The fresh recovery is published as idle and succeeded")
        runtime.onFreshCompletion = { freshCompleted.fulfill() }
        var publicationObserved = false
        let subscription = stateStore.objectWillChange.sink {
            Task { @MainActor in
                guard !publicationObserved, runtime.hasFinishedFreshRun,
                      stateStore.state.phase == .idle,
                      stateStore.state.lastOutcome == .succeeded else { return }
                publicationObserved = true
                published.fulfill()
            }
        }
        defer { subscription.cancel() }

        orchestrator.retryRootActionIfPossible()
        for _ in 0..<100 where runtime.runCount == 0 {
            await Task.yield()
        }
        XCTAssertEqual(runtime.runCount, 1)

        orchestrator.cancelForegroundCheck()
        orchestrator.retryRootActionIfPossible()
        let decisionCountWhileCancelling = decisionProvider.callCount
        XCTAssertEqual(runtime.runCount, 1)
        XCTAssertEqual(decisionCountWhileCancelling, 1)
        XCTAssertEqual(stateStore.state.phase, .recoveryRequired)

        runtime.finishCancellation()
        // The retry now performs actual disk-backed atomic recovery. Scheduling
        // yields alone do not witness its completion or the later publication.
        await fulfillment(of: [freshCompleted, published], timeout: 2)
        let finalDecisionCount = decisionProvider.callCount

        XCTAssertEqual(runtime.actions, [.requestRecovery, .requestRecovery])
        XCTAssertEqual(runtime.runCount, 2)
        XCTAssertEqual(finalDecisionCount, 2)
        XCTAssertEqual(stateStore.state.phase, .idle)
        XCTAssertEqual(stateStore.state.lastOutcome, .succeeded)
    }

    func testOptionsRecoveryRetryAndCheckAgainUseSeparateCallbacks() throws {
        let options = try source("iOSMerchandiseControl/OptionsView.swift")

        XCTAssertTrue(options.contains("syncState.phase == .recoveryRequired"))
        XCTAssertTrue(options.contains("requestExplicitRecovery()"))
        XCTAssertTrue(options.contains("requestAutomaticCloudCheck()"))
        XCTAssertTrue(options.contains("requestExplicitRecovery: requestExplicitRecoveryNow"))
    }

    func testTask134CatalogUpdatePayloadOnlyIncludesChangedFields() {
        let product = Product(
            barcode: "TASK134-FIELD-MASK",
            itemNumber: "STALE-ITEM",
            productName: "STALE-NAME",
            purchasePrice: 50,
            retailPrice: 120,
            stockQuantity: 7
        )

        let payload = CatalogPushService.makeProductUpdatePayload(
            product,
            changedFields: ["retailPrice"]
        )

        XCTAssertNil(payload.barcode)
        XCTAssertNil(payload.itemNumber)
        XCTAssertNil(payload.productName)
        XCTAssertNil(payload.secondProductName)
        XCTAssertNil(payload.purchasePrice)
        XCTAssertEqual(payload.retailPrice, 120)
        XCTAssertNil(payload.supplierID)
        XCTAssertNil(payload.categoryID)
        XCTAssertNil(payload.stockQuantity)
        XCTAssertNil(payload.deletedAt)
    }

    func testTask069CatalogUpdatePayloadAcceptsRelationNameAliases() {
        let supplierID = UUID()
        let categoryID = UUID()
        let product = Product(
            barcode: "TASK069-FIELD-ALIASES",
            productName: "Alias Product",
            supplier: Supplier(name: "Alias Supplier", remoteID: supplierID),
            category: ProductCategory(name: "Alias Category", remoteID: categoryID)
        )

        let payload = CatalogPushService.makeProductUpdatePayload(
            product,
            changedFields: ["supplierName", "categoryName"]
        )

        XCTAssertEqual(payload.supplierID, supplierID)
        XCTAssertEqual(payload.categoryID, categoryID)
        XCTAssertNil(payload.productName)
        XCTAssertNil(payload.deletedAt)
    }

    func testRemoteProductUpdatesAreShopScopedAndReadBackChecked() throws {
        let executor = try source("iOSMerchandiseControl/Sync/Remote/SupabaseRemoteQueryExecutor.swift")
        let executorUpdateStart = try XCTUnwrap(executor.range(of: "func updateRow"))
        let executorUpdateEnd = try XCTUnwrap(
            executor.range(
                of: "func exactRowCount",
                range: executorUpdateStart.upperBound..<executor.endIndex
            )
        )
        let executorUpdate = String(executor[executorUpdateStart.lowerBound..<executorUpdateEnd.lowerBound])

        XCTAssertTrue(executorUpdate.contains("selectedShopID(ownerUserID: ownerUserID)"))
        XCTAssertTrue(executorUpdate.contains(#"request = request.eq("shop_id", value: selectedShopID.uuidString)"#))

        let priceAdapter = try source("iOSMerchandiseControl/Sync/Remote/ProductPriceManualPushRemoteSupabaseAdapter.swift")
        let priceUpdateStart = try XCTUnwrap(priceAdapter.range(of: "func updateProduct"))
        let priceUpdateEnd = try XCTUnwrap(
            priceAdapter.range(
                of: "private func mapProductPriceManualPushPostgrestError",
                range: priceUpdateStart.upperBound..<priceAdapter.endIndex
            )
        )
        let priceUpdate = String(priceAdapter[priceUpdateStart.lowerBound..<priceUpdateEnd.lowerBound])

        // The old price mirror must issue no PATCH, even with a selected
        // shop. Check the actual versioned writer for the same scope filters,
        // full identity read-back, and both additional CAS preconditions.
        XCTAssertFalse(priceUpdate.contains(#".from("inventory_products")"#))
        XCTAssertTrue(priceUpdate.contains("Product writes require a version."))
        let start = try XCTUnwrap(executor.range(of: "func updateProductConditionally"))
        let end = try XCTUnwrap(executor.range(of: "return rows", range: start.upperBound..<executor.endIndex))
        let cas = String(executor[start.lowerBound..<end.upperBound])
        XCTAssertTrue(cas.contains("requireOwner() == ownerUserID"))
        XCTAssertTrue(cas.contains(#".eq("shop_id", value: shopID.uuidString)"#))
        XCTAssertTrue(cas.contains(#".eq("updated_at", value: expectedVersion.expectedUpdatedAt)"#))
        XCTAssertTrue(cas.contains(#".is("deleted_at", value: nil)"#))
        XCTAssertTrue(cas.contains("row.id == id && row.ownerUserID == ownerUserID && row.shopID == shopID"))
    }

    func testAutomaticCatalogCreatesUseDeterministicIDUpserts() throws {
        let adapter = try source(
            "iOSMerchandiseControl/Sync/Remote/CatalogRemoteSupabaseAdapter.swift"
        )
        let service = try source(
            "iOSMerchandiseControl/Sync/Automatic/Catalog/CatalogPushService.swift"
        )
        XCTAssertEqual(
            adapter.components(separatedBy: #".upsert(payloads, onConflict: "id""#).count - 1,
            3
        )
        let create = try XCTUnwrap(adapter.range(of: "func createProducts("))
        let update = try XCTUnwrap(adapter.range(of: "func updateProduct(", range: create.upperBound..<adapter.endIndex))
        let product = String(adapter[create.lowerBound..<update.lowerBound])
        XCTAssertTrue(product.contains(#".upsert(payloads, onConflict: "id", ignoreDuplicates: true)"#))
        XCTAssertFalse(adapter.contains("query.insertRows("))
        XCTAssertTrue(service.contains("catalog-create-v1"))
        XCTAssertTrue(service.contains("token.idempotencyKey"))
        XCTAssertFalse(service.contains("catalog-create-v1|barcode"))
    }

    @MainActor
    func testFacadeRepeatedCancellationDrainsConcurrentWaitersAndResumesAdmission() async throws {
        let owner = UUID()
        let defaults = makeVerifiedAutomaticDefaults(owner: owner, prefix: "Task146FacadeDrain")
        let enteredOrFinished = Task119AsyncGate()
        let provider = Task119BlockingCatalogProvider()
        provider.firstRunEntered = enteredOrFinished
        let facade = AutomaticSyncRuntimeFacade(
            authViewModel: SupabaseAuthViewModel(authService: nil),
            catalogPushProvider: provider,
            productPriceProvider: nil,
            historySessionProvider: nil,
            incrementalPullProvider: nil,
            activityRegistrationProvider: nil,
            defaults: defaults,
            authenticatedOwnerProvider: { owner }
        )
        let firstRun = Task { @MainActor in
            let result = await facade.run(action: .pushPending, source: .localMutation)
            // Also release the entry handshake if admission failed before the provider.
            await enteredOrFinished.open()
            return result
        }
        addTeardownBlock {
            // Open the fixture-owned hold before joining any real runtime work.
            await provider.releaseFirstRun()
            _ = await firstRun.value
            await facade.cancelAndWait()
            await facade.resumeAfterStoreReplacement()
        }
        await enteredOrFinished.wait()
        let initialCalls = await provider.callCount()
        guard initialCalls == 1 else {
            XCTFail("The real facade did not admit the held catalog provider")
            return
        }
        facade.cancel()
        facade.cancel()
        let competing = await facade.run(action: .pushPending, source: .localMutation)
        XCTAssertEqual(competing.status, .busy)
        let callsWhileHeld = await provider.callCount()
        XCTAssertEqual(callsWhileHeld, 1)

        let completedWaiters = Task119AsyncCounter()
        var firstWaiter: Task<Void, Never>?
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            firstWaiter = Task { @MainActor in
                // A synchronous entry signal; no claim about the private snapshot phase.
                entered.resume()
                await facade.cancelAndWait()
                _ = await completedWaiters.increment()
            }
        }
        var secondWaiter: Task<Void, Never>?
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            secondWaiter = Task { @MainActor in
                entered.resume()
                await facade.cancelAndWait()
                _ = await completedWaiters.increment()
            }
        }
        let drainTasks = [firstWaiter, secondWaiter].compactMap { $0 }
        XCTAssertEqual(drainTasks.count, 2)
        addTeardownBlock {
            await provider.releaseFirstRun()
            for drain in drainTasks { await drain.value }
            await facade.resumeAfterStoreReplacement()
        }
        let completionsBeforeRelease = await completedWaiters.value
        XCTAssertEqual(completionsBeforeRelease, 0)
        // Further admitted cancellation must be drained together with both waiters.
        facade.cancel()
        facade.cancel()
        await provider.releaseFirstRun()
        let firstResult = await firstRun.value
        XCTAssertEqual(firstResult.status, .cancelled)
        for drain in drainTasks { await drain.value }
        let completionsAfterDrain = await completedWaiters.value
        XCTAssertEqual(completionsAfterDrain, 2)
        let flightRunningAfterDrain = await AutomaticSyncSingleFlight.processShared.isRunning
        XCTAssertFalse(flightRunningAfterDrain)
        let suspendedAfterDrain = await AutomaticSyncSingleFlight.processShared.isSuspendedForStoreReplacement
        XCTAssertTrue(suspendedAfterDrain)
        let closedAdmission = await facade.run(action: .pushPending, source: .localMutation)
        XCTAssertEqual(closedAdmission.status, .busy)
        let callsBeforeResume = await provider.callCount()
        XCTAssertEqual(callsBeforeResume, 1)
        await facade.resumeAfterStoreReplacement()
        let nextRun = await facade.run(action: .pushPending, source: .localMutation)
        XCTAssertEqual(nextRun.status, .success)
        let callsAfterResume = await provider.callCount()
        XCTAssertEqual(callsAfterResume, 2)
        let flightRunningAfterResume = await AutomaticSyncSingleFlight.processShared.isRunning
        XCTAssertFalse(flightRunningAfterResume)
    }

    private func makeVerifiedAutomaticDefaults(owner: UUID, prefix: String) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "\(prefix)-\(UUID().uuidString)")!
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let shop = SelectedShop(
            shopID: UUID(),
            code: nil,
            name: "Task119 fixture shop",
            role: "owner",
            status: "active",
            selectable: true,
            canWrite: true
        )
        let selectedShopStore = SelectedShopStore(defaults: defaults)
        selectedShopStore.noteActiveAccount(accountHash)
        XCTAssertTrue(selectedShopStore.save(shop, accountHash: accountHash))
        XCTAssertTrue(AccountBindingStore(defaults: defaults).saveBinding(
            accountHash: accountHash,
            storeIdentity: shop.localStoreIdentity
        ))
        return defaults
    }
}

private final class Task119BlockingCatalogProvider: SyncCatalogPushProviding {
    private let started = Task119AsyncGate()
    private let release = Task119AsyncGate()
    private let counter = Task119AsyncCounter()
    var firstRunEntered: Task119AsyncGate? = nil

    func pushPendingCatalog(ownerUserID: UUID) async throws -> SyncCatalogPushResult {
        let call = await counter.increment()
        if call == 1 {
            await started.open()
            if let firstRunEntered { await firstRunEntered.open() }
            await release.wait()
        }
        var result = SyncCatalogPushResult()
        result.productCreates = 1
        return result
    }

    func waitUntilFirstRunStarted() async {
        await started.wait()
    }

    func releaseFirstRun() async {
        await release.open()
    }

    func callCount() async -> Int {
        await counter.value
    }
}

@MainActor
private final class Task132RecoveryRequiredIncrementalProvider: SyncIncrementalPullProviding {
    private let reason: String
    private var callCount = 0
    private var forcedFlags: [Bool] = []

    init(reason: String = "canonical_drift_detected") {
        self.reason = reason
    }

    func applyIncrementalRemoteChanges(ownerUserID: UUID) async throws -> SyncIncrementalPullSummary {
        makeSummary(forceLightReconcile: false)
    }

    func applyIncrementalRemoteChanges(
        ownerUserID: UUID,
        forceLightReconcile: Bool
    ) async throws -> SyncIncrementalPullSummary {
        makeSummary(forceLightReconcile: forceLightReconcile)
    }

    func forceLightReconcileFlags() -> [Bool] {
        forcedFlags
    }

    private func makeSummary(forceLightReconcile: Bool) -> SyncIncrementalPullSummary {
        callCount += 1
        forcedFlags.append(forceLightReconcile)
        guard callCount == 1 else {
            return SyncIncrementalPullSummary(
                syncType: .lightReconcile,
                watermarkBefore: 12,
                watermarkAfter: 12
            )
        }
        var summary = SyncIncrementalPullSummary(
            syncType: .lightReconcile,
            watermarkBefore: 10,
            watermarkAfter: 12
        )
        summary.requiresFullRecoveryReason = reason
        return summary
    }
}

@MainActor
private final class Task119CleanForcedReconcileProvider: SyncIncrementalPullProviding {
    private let watermark: Int64
    private var forcedFlags: [Bool] = []

    init(watermark: Int64) {
        self.watermark = watermark
    }

    func applyIncrementalRemoteChanges(ownerUserID: UUID) async throws -> SyncIncrementalPullSummary {
        makeSummary(forceLightReconcile: false)
    }

    func applyIncrementalRemoteChanges(
        ownerUserID: UUID,
        forceLightReconcile: Bool
    ) async throws -> SyncIncrementalPullSummary {
        makeSummary(forceLightReconcile: forceLightReconcile)
    }

    func forceLightReconcileFlags() -> [Bool] {
        forcedFlags
    }

    private func makeSummary(forceLightReconcile: Bool) -> SyncIncrementalPullSummary {
        forcedFlags.append(forceLightReconcile)
        return SyncIncrementalPullSummary(
            syncType: .lightReconcile,
            watermarkBefore: watermark,
            watermarkAfter: watermark
        )
    }
}

@MainActor
private final class Task119CountingCatalogProvider: SyncCatalogPushProviding {
    private(set) var callCount = 0

    func pushPendingCatalog(ownerUserID: UUID) async throws -> SyncCatalogPushResult {
        callCount += 1
        var result = SyncCatalogPushResult()
        result.productCreates = 1
        return result
    }
}

@MainActor
private final class Task139OutboxOnlyRegistrationProvider: SyncActivityRegistrationProviding {
    private(set) var registerCallCount = 0

    func loadSyncActivityRegistrationSnapshot(
        ownerUserID: UUID
    ) async throws -> SyncActivityRegistrationSnapshot {
        SyncActivityRegistrationSnapshot(readyToRegister: 1, waiting: 0, notRegisterable: 0)
    }

    func registerSyncActivities(
        ownerUserID: UUID
    ) async throws -> SyncActivityRegistrationResult {
        registerCallCount += 1
        return SyncActivityRegistrationResult(
            status: .success,
            summary: SyncActivityRegistrationSummary(
                registered: 1,
                waiting: 0,
                notRegisterable: 0
            )
        )
    }
}

@MainActor
private final class Task119RecordingRuntime: SyncAutomaticRuntimeProviding {
    private let verifiedResult: SyncAutomaticRunResult?
    private let underlyingRuntime: (any SyncAutomaticRuntimeProviding)?
    private let didComplete: (() -> Void)?
    init(verifiedResult: SyncAutomaticRunResult? = nil,
         underlyingRuntime: (any SyncAutomaticRuntimeProviding)? = nil,
         didComplete: (() -> Void)? = nil) {
        self.verifiedResult = verifiedResult
        self.underlyingRuntime = underlyingRuntime
        self.didComplete = didComplete
    }
    private(set) var actions: [SyncAction] = []
    private(set) var sources: [SyncAutomaticTriggerSource] = []
    private(set) var results: [SyncAutomaticRunResult] = []

    var isRunning: Bool { false }

    func run(
        action: SyncAction,
        source: SyncAutomaticTriggerSource
    ) async -> SyncAutomaticRunResult {
        actions.append(action)
        sources.append(source)
        if let underlyingRuntime {
            let result = await underlyingRuntime.run(action: action, source: source)
            results.append(result)
            didComplete?()
            return result
        }
        if action == .requestRecovery, let verifiedResult { return verifiedResult }
        return .success(
            didWork: false,
            verifiedConvergence: action == .requestRecovery
        )
    }

    func cancel() {}
    func cancelAndWait() async {}
    func resumeAfterStoreReplacement() async {}
}

@MainActor
private final class Task139AlwaysBusyRuntime: SyncAutomaticRuntimeProviding {
    private(set) var runCount = 0

    var isRunning: Bool { false }

    func run(
        action: SyncAction,
        source: SyncAutomaticTriggerSource
    ) async -> SyncAutomaticRunResult {
        runCount += 1
        return .busy()
    }

    func cancel() {}
    func cancelAndWait() async {}
    func resumeAfterStoreReplacement() async {}
}

@MainActor
private final class Task119BlockingRecoveryRuntime: SyncAutomaticRuntimeProviding {
    private var continuation: CheckedContinuation<SyncAutomaticRunResult, Never>?
    private(set) var hasStarted = false

    var isRunning: Bool { continuation != nil }

    func run(
        action: SyncAction,
        source: SyncAutomaticTriggerSource
    ) async -> SyncAutomaticRunResult {
        hasStarted = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        continuation?.resume(returning: .cancelled())
        continuation = nil
    }

    func cancelAndWait() async {
        cancel()
    }

    func resumeAfterStoreReplacement() async {}
}

@MainActor
private final class Task139CommittedAfterCancelRuntime: SyncAutomaticRuntimeProviding {
    private let verifiedResult: SyncAutomaticRunResult
    init(verifiedResult: SyncAutomaticRunResult) { self.verifiedResult = verifiedResult }
    private var continuation: CheckedContinuation<SyncAutomaticRunResult, Never>?
    private(set) var hasStarted = false

    var isRunning: Bool { continuation != nil }

    func run(
        action: SyncAction,
        source: SyncAutomaticTriggerSource
    ) async -> SyncAutomaticRunResult {
        hasStarted = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() {
        // Simulates cancellation after the provider crossed its terminal
        // durable boundary but before the verified result reached the caller.
    }

    func cancelAndWait() async {}
    func resumeAfterStoreReplacement() async {}

    func finishDurableCommit() {
        continuation?.resume(returning: verifiedResult)
        continuation = nil
    }
}

@MainActor
private final class Task119DelayedCancellationRecoveryRuntime: SyncAutomaticRuntimeProviding {
    private let freshResult: @MainActor () async -> SyncAutomaticRunResult
    init(freshResult: @escaping @MainActor () async -> SyncAutomaticRunResult) { self.freshResult = freshResult }
    private var continuation: CheckedContinuation<SyncAutomaticRunResult, Never>?
    private var freshRunTask: Task<SyncAutomaticRunResult, Never>?
    private(set) var hasFinishedFreshRun = false
    var onFreshCompletion: (@MainActor () -> Void)?
    private(set) var actions: [SyncAction] = []
    private(set) var runCount = 0

    var isRunning: Bool { continuation != nil || freshRunTask != nil }

    func run(
        action: SyncAction,
        source: SyncAutomaticTriggerSource
    ) async -> SyncAutomaticRunResult {
        actions.append(action)
        runCount += 1
        guard runCount == 1 else {
            let task = Task { @MainActor in await self.freshResult() }
            freshRunTask = task
            let result = await task.value
            freshRunTask = nil
            hasFinishedFreshRun = true
            onFreshCompletion?()
            return result
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func cancel() { freshRunTask?.cancel() }

    func cancelAndWait() async {
        finishCancellation()
        let task = freshRunTask
        task?.cancel()
        if let task { _ = await task.value }
    }

    func resumeAfterStoreReplacement() async {}

    func finishCancellation() {
        continuation?.resume(returning: .cancelled())
        continuation = nil
    }
}

@MainActor
private final class Task119NoOpDecisionInputProvider: SyncDecisionInputProviding {
    private(set) var callCount = 0

    func updateNetworkStatus(_ status: AutomaticSyncNetworkStatus) async {}
    func recordRealtimeEvent() async {}

    func makeSnapshot(
        triggerSource: SyncAutomaticTriggerSource,
        isAuthenticated: Bool,
        ownerUserID: UUID?,
        isSyncBusy: Bool
    ) async -> SyncDecisionInputSnapshot {
        callCount += 1
        return SyncDecisionInputSnapshot(
            triggerSource: triggerSource,
            isAuthenticated: true,
            ownerUserID: UUID(),
            ownerStoreBindingResolution: .matched,
            accountBindingMatches: true,
            networkStatus: .satisfied,
            pendingLocalChanges: .empty,
            pendingOutboxCount: 0,
            requiresBootstrap: false,
            requiresFullRecovery: false,
            hasRecoveryDrift: false,
            hasRealtimeEvent: false,
            isSyncBusy: false,
            hasStateReadFailure: false,
            requestsLightReconcile: false
        )
    }
}

private final class Task136NoWorkIncrementalProvider: SyncIncrementalPullProviding {
    func applyIncrementalRemoteChanges(ownerUserID: UUID) async throws -> SyncIncrementalPullSummary {
        .noWork(watermark: 136)
    }
}

@MainActor
private final class Task132SnapshotRecoveryProvider: SyncRecoverySnapshotPullProviding {
    nonisolated let publicationMode = SyncRecoverySnapshotPublicationMode.atomicGeneration
    private let defaults: UserDefaults?
    private let pauseAfterCompletion: Bool
    private let durableCompletionGate = Task119AsyncGate()
    private let durableCompletionRelease = Task119AsyncGate()
    private(set) var callCount = 0

    init(
        defaults: UserDefaults? = nil,
        pauseAfterCompletion: Bool = false
    ) {
        self.defaults = defaults
        self.pauseAfterCompletion = pauseAfterCompletion
    }

    func recoverFromRemoteSnapshot(ownerUserID: UUID) async throws -> SyncRecoverySnapshotPullSummary {
        callCount += 1
        guard let defaults else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        let bindingStore = AccountBindingStore(defaults: defaults)
        let initialScope = try Task126OwnerStoreGate.requireCurrentAutomaticScope(
            ownerUserID: ownerUserID,
            defaults: defaults
        )
        if !bindingStore.hasPendingReplacementJournal {
            guard bindingStore.beginSameScopeRecovery(
                accountHash: initialScope.accountHash,
                storeIdentity: initialScope.storeIdentity,
                reason: "task132_atomic_fixture",
                deviceIdentityHash: initialScope.deviceIdentityHash
            ) else {
                throw Task126OwnerStoreGateError.replacementInterrupted
            }
        }
        var scope = try Task126OwnerStoreGate.captureAutomaticScope(
            ownerUserID: ownerUserID,
            defaults: defaults,
            allowsPendingReplacement: true
        )
        let generationID = UUID()
        let baselineRunID = UUID()
        let checkpoint = makeCheckpoint(scope: scope, watermark: 12)
        guard bindingStore.recordPendingRecoveryStaging(
            accountHash: scope.accountHash,
            storeIdentity: scope.storeIdentity,
            deviceIdentityHash: scope.deviceIdentityHash,
            generationID: generationID,
            scope: scope
        ) else {
            throw Task126OwnerStoreGateError.replacementInterrupted
        }
        scope = try Task126OwnerStoreGate.captureAutomaticScope(
            ownerUserID: ownerUserID,
            defaults: defaults,
            allowsPendingReplacement: true
        )
        guard bindingStore.recordPendingRecoveryVerified(
            accountHash: scope.accountHash,
            storeIdentity: scope.storeIdentity,
            deviceIdentityHash: scope.deviceIdentityHash,
            generationID: generationID,
            checkpointDigest: checkpoint.checkpointDigest,
            watermark: 12,
            baselineRunID: baselineRunID,
            scope: scope
        ) else {
            throw Task126OwnerStoreGateError.replacementInterrupted
        }
        scope = try Task126OwnerStoreGate.captureAutomaticScope(
            ownerUserID: ownerUserID,
            defaults: defaults,
            allowsPendingReplacement: true
        )
        let manifest = SyncStoreGenerationManifest(
            generationID: generationID,
            relativeStorePath: "generations/\(generationID.uuidString.lowercased())/store.sqlite",
            accountHash: scope.accountHash,
            shopID: scope.shopID,
            storeIdentity: scope.storeIdentity,
            deviceIdentityHash: scope.deviceIdentityHash,
            recoveryMode: .sameScopeRecovery,
            checkpointBeforeDownload: checkpoint,
            checkpoint: checkpoint,
            localVerification: makeReceipt(checkpoint: checkpoint),
            baselineRunID: baselineRunID
        )
        guard try bindingStore.commitActivatedGeneration(
            manifest,
            expectedLeaseGeneration: scope.leaseGeneration
        ) else {
            throw Task126OwnerStoreGateError.replacementInterrupted
        }
        scope = try Task126OwnerStoreGate.captureAutomaticScope(
            ownerUserID: ownerUserID,
            defaults: defaults,
            allowsPendingReplacement: true
        )
        guard try bindingStore.completePendingReplacementRecovery(
            accountHash: scope.accountHash,
            storeIdentity: scope.storeIdentity,
            expectedLeaseGeneration: scope.leaseGeneration
        ) else {
            throw Task126OwnerStoreGateError.replacementInterrupted
        }
        if pauseAfterCompletion {
            await durableCompletionGate.open()
            await durableCompletionRelease.wait()
        }
        return SyncRecoverySnapshotPullSummary(
            catalog: SupabasePullApplyResult(
                inserted: 1,
                updated: 0,
                suppliersCreated: 1,
                categoriesCreated: 1
            ),
            history: HistorySessionPullResult(),
            productPrices: ProductPriceApplyResult(
                inserted: 1,
                skippedExisting: 0,
                totalConsidered: 1
            ),
            watermarkAfter: 12,
            activatedGenerationID: generationID,
            completedRecoveryJournal: true
        )
    }

    func waitUntilDurablyCompleted() async {
        await durableCompletionGate.wait()
    }

    func releaseAfterDurableCompletion() async {
        await durableCompletionRelease.open()
    }

    private func makeCheckpoint(
        scope: Task126VerifiedOwnerStoreScope,
        watermark: Int64
    ) -> ShopSyncRecoveryCheckpoint {
        let emptyDigest = ShopSyncRecoveryEntityDigest(
            activeCount: 0,
            tombstoneCount: 0,
            idSetDigest: String(repeating: "1", count: 64),
            versionDigest: String(repeating: "2", count: 64)
        )
        let productDigest = ShopSyncRecoveryEntityDigest(
            activeCount: 0,
            tombstoneCount: 0,
            idSetDigest: String(repeating: "1", count: 64),
            versionDigest: String(repeating: "2", count: 64),
            identityDigest: String(repeating: "3", count: 64)
        )
        return ShopSyncRecoveryCheckpoint(
            schemaVersion: "shop-sync-recovery-checkpoint-v1",
            shopId: scope.shopID,
            scope: ShopSyncRecoveryScope(
                kind: "shop_scoped",
                key: ShopSyncRecoveryCanonical.sha256(
                    scope.shopID.uuidString.lowercased()
                        + ":shop_scoped:-:"
                        + scope.deviceIdentityHash
                ),
                legacyOwnerKey: nil,
                accountKey: scope.accountHash,
                deviceKey: scope.deviceIdentityHash
            ),
            syncEvents: ShopSyncRecoveryEventCheckpoint(maxId: String(watermark)),
            catalog: ShopSyncRecoveryCatalogDigest(
                suppliers: emptyDigest,
                categories: emptyDigest,
                products: productDigest,
                digest: String(repeating: "5", count: 64)
            ),
            prices: emptyDigest,
            history: emptyDigest,
            images: emptyDigest,
            integrity: ShopSyncRecoveryIntegrity(
                productCategoryViolationCount: 0,
                productSupplierViolationCount: 0,
                priceProductViolationCount: 0,
                primaryImageViolationCount: 0,
                historyIdViolationCount: 0,
                totalViolationCount: 0
            ),
            checkpointDigest: String(repeating: "6", count: 64)
        )
    }

    private func makeReceipt(
        checkpoint: ShopSyncRecoveryCheckpoint
    ) -> ShopSyncRecoveryLocalVerificationReceipt {
        ShopSyncRecoveryLocalVerificationReceipt(
            suppliers: checkpoint.catalog.suppliers,
            categories: checkpoint.catalog.categories,
            products: checkpoint.catalog.products,
            prices: checkpoint.prices,
            history: checkpoint.history,
            images: checkpoint.images,
            catalogDigest: checkpoint.catalog.digest,
            relationshipViolationCount: 0,
            pendingLocalCount: 0,
            outboxCount: 0
        )
    }
}

private actor Task119AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private actor Task119AsyncCounter {
    private var count = 0

    var value: Int {
        count
    }

    func increment() -> Int {
        count += 1
        return count
    }
}
