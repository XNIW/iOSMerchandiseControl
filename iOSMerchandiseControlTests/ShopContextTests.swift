import XCTest
@testable import iOSMerchandiseControl

final class ShopContextTests: XCTestCase {
    @MainActor
    func testSlowCheckingKeepsPreviouslyAuthorizedLocalShopBeforeResponse() async throws {
        let owner = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let persisted = selectedShop(id: UUID(), name: "Authorized local shop")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(accountHash: accountHash, storeIdentity: persisted.localStoreIdentity))
        let fetcher = DeferredLinkedShopFetcher()
        let store = ShopContextStore(fetcher: fetcher, selectedStore: selectedStore, accountBindingStore: bindingStore)
        let refresh = Task { await store.refresh(ownerUserID: owner) }
        defer { fetcher.resume(call: 0, shops: []); refresh.cancel() }
        try await fetcher.waitForCallCount(1)
        XCTAssertEqual(store.context.selectedShop, persisted, "Local shop presentation must survive while the real discovery call is still held")
        XCTAssertFalse(store.context.syncAllowed, "Local usability must not grant an online RPC permission")
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        fetcher.resume(call: 0, shops: [linkedShop(id: persisted.shopID, name: persisted.name)])
        await refresh.value
        XCTAssertTrue(store.context.syncAllowed)
    }

    @MainActor
    func testTransientDiscoveryFailureKeepsSameScopeRecoveryLocalShopWithoutOnlinePermission() async {
        let owner = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let persisted = selectedShop(id: UUID(), name: "Recovery local shop")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(accountHash: accountHash, storeIdentity: persisted.localStoreIdentity))
        let deviceID = DeviceInstallIDStore(defaults: defaults).deviceInstallID
        XCTAssertTrue(bindingStore.beginSameScopeRecovery(accountHash: accountHash,
            storeIdentity: persisted.localStoreIdentity, reason: "TASK144_LOCAL_CHECKING",
            deviceIdentityHash: DeviceInstallIDStore.identityHash(for: deviceID)))
        let store = ShopContextStore(fetcher: LocalAvailabilityFailingShopFetcher(
            error: .networkError(statusCode: nil, message: nil)), selectedStore: selectedStore, accountBindingStore: bindingStore)
        await store.refresh(ownerUserID: owner)
        XCTAssertEqual(store.context.selectedShop, persisted)
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash), persisted)
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertEqual(bindingStore.pendingRecoveryJournal?.mode, .sameScopeRecovery)
    }

    @MainActor
    func testTransientDiscoveryRetryCoalescesAndRevalidatesSameScope() async throws {
        let owner = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let persisted = selectedShop(id: UUID(), name: "Offline reopened shop")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(accountHash: accountHash, storeIdentity: persisted.localStoreIdentity))
        let fetcher = DeferredLinkedShopFetcher()
        let store = ShopContextStore(fetcher: fetcher, selectedStore: selectedStore, accountBindingStore: bindingStore)
        let initial = Task { await store.refresh(ownerUserID: owner) }
        defer { fetcher.resume(call: 0, shops: []); initial.cancel() }
        try await fetcher.waitForCallCount(1)
        fetcher.fail(call: 0, error: SupabaseTransportClientError.networkError(statusCode: nil, message: nil))
        await initial.value
        XCTAssertTrue(store.needsTransientDiscoveryRetry(ownerUserID: owner))
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertEqual(store.context.selectedShop, persisted)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        await store.retryTransientDiscoveryIfNeeded(ownerUserID: UUID())
        XCTAssertEqual(fetcher.callCount, 1, "A different account cannot consume the retry")

        let retry = Task { await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner) }
        defer { fetcher.resume(call: 1, shops: []); retry.cancel() }
        try await fetcher.waitForCallCount(2)
        let competingRetryNeeded = store.needsTransientDiscoveryRetry(ownerUserID: owner)
        XCTAssertFalse(competingRetryNeeded, "An in-flight retry owns discovery")
        if !competingRetryNeeded { await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner) }
        XCTAssertEqual(fetcher.callCount, 2)
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertEqual(store.context.selectedShop, persisted)
        fetcher.resume(call: 1, shops: [linkedShop(id: persisted.shopID, name: persisted.name)])
        await retry.value
        XCTAssertTrue(store.context.syncAllowed)
        XCTAssertTrue(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertEqual(store.context.selectedShop?.shopID, persisted.shopID)
        XCTAssertEqual(bindingStore.currentBinding?.storeIdentity, persisted.localStoreIdentity)
        XCTAssertFalse(store.needsTransientDiscoveryRetry(ownerUserID: owner))
        await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner)
        XCTAssertEqual(fetcher.callCount, 2, "A verified context must not rediscover on every poll")
    }

    @MainActor
    func testCancelledDiscoveryRetryDiscardsLateResultAndRearmsOriginalScope() async throws {
        let owner = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let persisted = selectedShop(id: UUID(), name: "Retained authorized shop")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(accountHash: accountHash, storeIdentity: persisted.localStoreIdentity))
        let fetcher = DeferredLinkedShopFetcher()
        let store = ShopContextStore(fetcher: fetcher, selectedStore: selectedStore, accountBindingStore: bindingStore)
        let initial = Task { await store.refresh(ownerUserID: owner) }
        defer { fetcher.resume(call: 0, shops: []); initial.cancel() }
        try await fetcher.waitForCallCount(1)
        fetcher.fail(call: 0, error: AutomaticSyncFailure.classify(URLError(.networkConnectionLost)))
        await initial.value
        XCTAssertTrue(store.needsTransientDiscoveryRetry(ownerUserID: owner), "The authenticated transport may return a structured failure before the RPC")

        let cancelled = Task { await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner) }
        defer { fetcher.resume(call: 1, shops: []); cancelled.cancel() }
        try await fetcher.waitForCallCount(2)
        cancelled.cancel()
        fetcher.resume(call: 1, shops: [linkedShop(id: UUID(), name: "Late unrelated shop")])
        await cancelled.value
        XCTAssertTrue(store.needsTransientDiscoveryRetry(ownerUserID: owner))
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash), persisted)

        var leaseIsCurrent = true
        let retired = Task { await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner) { leaseIsCurrent } }
        defer { fetcher.resume(call: 2, shops: []); retired.cancel() }
        try await fetcher.waitForCallCount(3)
        leaseIsCurrent = false
        fetcher.resume(call: 2, shops: [linkedShop(id: UUID(), name: "Retired root response")])
        await retired.value
        XCTAssertTrue(store.needsTransientDiscoveryRetry(ownerUserID: owner))
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash), persisted)

        let genuine = Task { await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner) }
        defer { fetcher.resume(call: 3, shops: []); genuine.cancel() }
        try await fetcher.waitForCallCount(4)
        fetcher.resume(call: 3, shops: [linkedShop(id: persisted.shopID, name: persisted.name)])
        await genuine.value
        XCTAssertTrue(store.context.syncAllowed)
        XCTAssertTrue(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertEqual(bindingStore.currentBinding?.storeIdentity, persisted.localStoreIdentity)
        XCTAssertFalse(store.needsTransientDiscoveryRetry(ownerUserID: owner))

        let revalidatedSelection = try XCTUnwrap(store.context.selectedShop)
        let anotherFailure = Task { await store.refresh(ownerUserID: owner) }
        defer { fetcher.resume(call: 4, shops: []); anotherFailure.cancel() }
        try await fetcher.waitForCallCount(5)
        fetcher.fail(call: 4, error: AutomaticSyncFailure.classify(URLError(.notConnectedToInternet)))
        await anotherFailure.value
        let scopeLost = Task { await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner) }
        defer { fetcher.resume(call: 5, shops: []); scopeLost.cancel() }
        try await fetcher.waitForCallCount(6)
        bindingStore.clearBinding()
        fetcher.resume(call: 5, shops: [linkedShop(id: UUID(), name: "Invalidated binding response")])
        await scopeLost.value
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash), revalidatedSelection)
        XCTAssertFalse(store.needsTransientDiscoveryRetry(ownerUserID: owner), "Lost local authority must not rearm the retry")
    }

    @MainActor
    func testRetryWithOnlyDifferentShopDoesNotAutomaticallySelectIt() async throws {
        let fixture = try await makeTransientRetryFixture()
        let retry = Task { await fixture.store.retryTransientDiscoveryIfNeeded(ownerUserID: fixture.owner) }
        defer { fixture.fetcher.resume(call: 1, shops: []); retry.cancel() }
        try await fixture.fetcher.waitForCallCount(2)
        fixture.fetcher.resume(call: 1, shops: [linkedShop(id: UUID(), name: "Different shop B")])
        await retry.value
        XCTAssertNil(fixture.store.context.selectedShop, "Automatic retry must never switch A to B")
        XCTAssertNil(fixture.selection.selectedShop(accountHash: fixture.hash))
        XCTAssertFalse(fixture.store.context.syncAllowed)
        XCTAssertFalse(fixture.selection.isResolutionReady(accountHash: fixture.hash))
        XCTAssertEqual(fixture.binding.currentBinding?.storeIdentity, fixture.shop.localStoreIdentity)
        XCTAssertFalse(fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner))
    }

    @MainActor
    func testRetrySameReadOnlyShopPreservesSelectionWithoutOnlineWriteAuthority() async throws {
        let fixture = try await makeTransientRetryFixture()
        let retry = Task { await fixture.store.retryTransientDiscoveryIfNeeded(ownerUserID: fixture.owner) }
        defer { fixture.fetcher.resume(call: 1, shops: []); retry.cancel() }
        try await fixture.fetcher.waitForCallCount(2)
        fixture.fetcher.resume(call: 1, shops: [linkedShop(id: fixture.shop.shopID, name: fixture.shop.name, canWrite: false)])
        await retry.value
        XCTAssertEqual(fixture.store.context.selectedShop?.shopID, fixture.shop.shopID)
        XCTAssertEqual(fixture.selection.selectedShop(accountHash: fixture.hash)?.canWrite, false)
        XCTAssertFalse(fixture.store.context.syncAllowed)
        XCTAssertFalse(fixture.selection.isResolutionReady(accountHash: fixture.hash))
        XCTAssertThrowsError(try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: fixture.owner, defaults: fixture.defaults))
        XCTAssertFalse(fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner))
    }

    @MainActor
    func testRetryDiscardsABASelectionStampAndLogoutResults() async throws {
        let fixture = try await makeTransientRetryFixture()
        let originalStamp = fixture.selection.readSelectionStamp(accountHash: fixture.hash)
        let retry = Task { await fixture.store.retryTransientDiscoveryIfNeeded(ownerUserID: fixture.owner) }
        defer { fixture.fetcher.resume(call: 1, shops: []); retry.cancel() }
        try await fixture.fetcher.waitForCallCount(2)
        XCTAssertTrue(fixture.selection.save(selectedShop(id: UUID(), name: "Temporary B"), accountHash: fixture.hash))
        XCTAssertTrue(fixture.selection.save(fixture.shop, accountHash: fixture.hash))
        fixture.selection.markResolutionUnresolved(accountHash: fixture.hash)
        XCTAssertNotEqual(fixture.selection.readSelectionStamp(accountHash: fixture.hash), originalStamp)
        fixture.fetcher.resume(call: 1, shops: [linkedShop(id: fixture.shop.shopID, name: fixture.shop.name)])
        await retry.value
        XCTAssertFalse(fixture.selection.isResolutionReady(accountHash: fixture.hash), "Returning to A cannot authorize a stale A response")
        XCTAssertFalse(fixture.store.context.syncAllowed)
        XCTAssertFalse(fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner))

        let other = try await makeTransientRetryFixture()
        let loggedOut = Task { await other.store.retryTransientDiscoveryIfNeeded(ownerUserID: other.owner) }
        defer { other.fetcher.resume(call: 1, shops: []); loggedOut.cancel() }
        try await other.fetcher.waitForCallCount(2)
        await other.store.refresh(ownerUserID: nil)
        other.fetcher.resume(call: 1, shops: [linkedShop(id: other.shop.shopID, name: other.shop.name)])
        await loggedOut.value
        XCTAssertEqual(other.store.context, .legacy)
        XCTAssertFalse(other.selection.isResolutionReady(accountHash: other.hash))
        XCTAssertFalse(other.store.needsTransientDiscoveryRetry(ownerUserID: other.owner))

        let failing = try await makeTransientRetryFixture()
        let lateFailure = Task { await failing.store.retryTransientDiscoveryIfNeeded(ownerUserID: failing.owner) }
        defer { failing.fetcher.resume(call: 1, shops: []); lateFailure.cancel() }
        try await failing.fetcher.waitForCallCount(2)
        XCTAssertTrue(failing.selection.save(selectedShop(id: UUID(), name: "Temporary B"), accountHash: failing.hash))
        XCTAssertTrue(failing.selection.save(failing.shop, accountHash: failing.hash))
        failing.selection.markResolutionUnresolved(accountHash: failing.hash)
        failing.fetcher.fail(call: 1, error: AutomaticSyncFailure.classify(URLError(.networkConnectionLost)))
        await lateFailure.value
        XCTAssertFalse(failing.store.needsTransientDiscoveryRetry(ownerUserID: failing.owner), "A late failure cannot rearm a superseded selection")
        XCTAssertFalse(failing.selection.isResolutionReady(accountHash: failing.hash))

        let ready = try await makeTransientRetryFixture()
        let stale = Task { await ready.store.retryTransientDiscoveryIfNeeded(ownerUserID: ready.owner) }
        defer { ready.fetcher.resume(call: 1, shops: []); stale.cancel() }
        try await ready.fetcher.waitForCallCount(2)
        XCTAssertTrue(ready.selection.markResolutionReady(accountHash: ready.hash))
        ready.fetcher.resume(call: 1, shops: [linkedShop(id: UUID(), name: "Stale different shop")])
        await stale.value
        XCTAssertTrue(ready.selection.isResolutionReady(accountHash: ready.hash), "A newer ready state must not be overwritten")
        XCTAssertEqual(ready.selection.selectedShop(accountHash: ready.hash), ready.shop)
        XCTAssertFalse(ready.store.needsTransientDiscoveryRetry(ownerUserID: ready.owner))
    }

    @MainActor
    func testRetryBudgetIsBoundedAndTransportCancellationIsNotTransient() async throws {
        let fixture = try await makeTransientRetryFixture()
        for call in 1...3 {
            guard fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner) else {
                XCTFail("Expected a bounded discovery opportunity")
                return
            }
            let retry = Task { await fixture.store.retryTransientDiscoveryIfNeeded(ownerUserID: fixture.owner) }
            defer { fixture.fetcher.resume(call: call, shops: []); retry.cancel() }
            try await fixture.fetcher.waitForCallCount(call + 1)
            fixture.fetcher.fail(call: call, error: AutomaticSyncFailure.classify(URLError(.notConnectedToInternet)))
            await retry.value
        }
        XCTAssertFalse(fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner), "A prolonged outage must exhaust automatic poll attempts")
        XCTAssertEqual(fixture.fetcher.callCount, 4)
        XCTAssertFalse(fixture.store.context.syncAllowed)
        // A genuine new foreground/network opportunity reopens the finite window.
        fixture.store.renewTransientDiscoveryBudget(ownerUserID: fixture.owner)
        XCTAssertTrue(fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner))
        let resumed = Task { await fixture.store.retryTransientDiscoveryIfNeeded(ownerUserID: fixture.owner) }
        defer { fixture.fetcher.resume(call: 4, shops: []); resumed.cancel() }
        try await fixture.fetcher.waitForCallCount(5)
        fixture.fetcher.resume(call: 4, shops: [linkedShop(id: fixture.shop.shopID, name: fixture.shop.name)])
        await resumed.value
        XCTAssertTrue(fixture.store.context.syncAllowed)
        XCTAssertFalse(fixture.store.needsTransientDiscoveryRetry(ownerUserID: fixture.owner))

        let other = try await makeTransientRetryFixture()
        let cancelled = Task { await other.store.retryTransientDiscoveryIfNeeded(ownerUserID: other.owner) }
        defer { other.fetcher.resume(call: 1, shops: []); cancelled.cancel() }
        try await other.fetcher.waitForCallCount(2)
        other.fetcher.fail(call: 1, error: URLError(.cancelled))
        await cancelled.value
        XCTAssertFalse(other.store.needsTransientDiscoveryRetry(ownerUserID: other.owner))
        XCTAssertFalse(other.store.context.syncAllowed)

        let overlap = try await makeTransientRetryFixture()
        for call in 1...3 {
            let retry = Task { await overlap.store.retryTransientDiscoveryIfNeeded(ownerUserID: overlap.owner) }
            defer { overlap.fetcher.resume(call: call, shops: []); retry.cancel() }
            try await overlap.fetcher.waitForCallCount(call + 1)
            if call == 3 {
                overlap.store.renewTransientDiscoveryBudget(ownerUserID: overlap.owner)
                let eligible = overlap.store.needsTransientDiscoveryRetry(ownerUserID: overlap.owner)
                XCTAssertFalse(eligible, "A real reconnect during an in-flight retry must not start another RPC")
                if !eligible { await overlap.store.retryTransientDiscoveryIfNeeded(ownerUserID: overlap.owner) }
                XCTAssertEqual(overlap.fetcher.callCount, 4)
            }
            overlap.fetcher.fail(call: call, error: AutomaticSyncFailure.classify(URLError(.networkConnectionLost)))
            await retry.value
        }
        XCTAssertTrue(overlap.store.needsTransientDiscoveryRetry(ownerUserID: overlap.owner),
            "The fresh opportunity during the third request must not be lost")
        let renewed = Task { await overlap.store.retryTransientDiscoveryIfNeeded(ownerUserID: overlap.owner) }
        defer { overlap.fetcher.resume(call: 4, shops: []); renewed.cancel() }
        try await overlap.fetcher.waitForCallCount(5)
        overlap.fetcher.resume(call: 4, shops: [linkedShop(id: overlap.shop.shopID, name: overlap.shop.name)])
        await renewed.value
        XCTAssertTrue(overlap.store.context.syncAllowed)
        XCTAssertFalse(overlap.store.needsTransientDiscoveryRetry(ownerUserID: overlap.owner))
    }

    @MainActor
    private func makeTransientRetryFixture() async throws -> (owner: UUID, hash: String, defaults: UserDefaults,
        selection: SelectedShopStore, binding: AccountBindingStore, shop: SelectedShop,
        fetcher: DeferredLinkedShopFetcher, store: ShopContextStore) {
        let owner = UUID()
        let defaults = makeDefaults()
        let selection = SelectedShopStore(defaults: defaults)
        let binding = AccountBindingStore(defaults: defaults)
        let hash = AccountBindingStore.accountHash(for: owner)
        let shop = selectedShop(id: UUID(), name: "Original shop A")
        XCTAssertTrue(selection.save(shop, accountHash: hash))
        XCTAssertTrue(binding.saveBinding(accountHash: hash, storeIdentity: shop.localStoreIdentity))
        let fetcher = DeferredLinkedShopFetcher()
        let store = ShopContextStore(fetcher: fetcher, selectedStore: selection, accountBindingStore: binding)
        let initial = Task { await store.refresh(ownerUserID: owner) }
        defer { fetcher.resume(call: 0, shops: []); initial.cancel() }
        try await fetcher.waitForCallCount(1)
        fetcher.fail(call: 0, error: AutomaticSyncFailure.classify(URLError(.notConnectedToInternet)))
        await initial.value
        XCTAssertTrue(store.needsTransientDiscoveryRetry(ownerUserID: owner))
        return (owner, hash, defaults, selection, binding, shop, fetcher, store)
    }

    @MainActor
    func testConfirmedDiscoveryPermissionRefusalDoesNotRetainOfflineAuthorization() async {
        let owner = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let persisted = selectedShop(id: UUID(), name: "Refused shop")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(accountHash: accountHash, storeIdentity: persisted.localStoreIdentity))
        let store = ShopContextStore(fetcher: LocalAvailabilityFailingShopFetcher(
            error: .permissionDeniedOrRLS(statusCode: 403, code: "42501", message: nil)),
            selectedStore: selectedStore, accountBindingStore: bindingStore)
        await store.refresh(ownerUserID: owner)
        XCTAssertNil(store.context.selectedShop)
        XCTAssertNil(selectedStore.selectedShop(accountHash: accountHash))
        XCTAssertFalse(store.context.syncAllowed)
        XCTAssertFalse(store.needsTransientDiscoveryRetry(ownerUserID: owner), "Permission refusal is not a discovery retry")
        await store.retryTransientDiscoveryIfNeeded(ownerUserID: owner)
        XCTAssertNil(store.context.selectedShop)
        XCTAssertEqual(bindingStore.currentBinding?.storeIdentity, persisted.localStoreIdentity,
            "Refused authorization must not delete or rebind the previous store and queue")
    }

    func testZeroLinkedShopsKeepsLegacyCleanPresentation() {
        let persisted = selectedShop(id: UUID(), name: "Old shop")

        let resolution = ShopContextResolver.resolve(
            accountHash: "account-a",
            linkedShops: [],
            persistedSelection: persisted,
            now: Date(timeIntervalSince1970: 10)
        )
        let presentation = InventoryHomeShopContextPresentation.make(context: resolution.context)

        XCTAssertNil(resolution.context.selectedShop)
        XCTAssertNil(resolution.selectedShopToPersist)
        XCTAssertFalse(resolution.context.syncAllowed)
        XCTAssertNil(presentation.shopName)
        XCTAssertFalse(presentation.showsSwitcher)
        XCTAssertNil(presentation.activeShopID)
    }

    func testOneLinkedShopAutoSelectsAndShowsNameWithoutSwitcher() {
        let shop = linkedShop(id: UUID(), name: "Centro")

        let resolution = ShopContextResolver.resolve(
            accountHash: "account-a",
            linkedShops: [shop],
            persistedSelection: nil,
            now: Date(timeIntervalSince1970: 20)
        )
        let presentation = InventoryHomeShopContextPresentation.make(context: resolution.context)

        XCTAssertEqual(resolution.context.selectedShop?.shopID, shop.shopID)
        XCTAssertEqual(resolution.selectedShopToPersist?.shopID, shop.shopID)
        XCTAssertEqual(presentation.shopName, "Centro")
        XCTAssertFalse(presentation.showsSwitcher)
        XCTAssertEqual(presentation.activeShopID, shop.shopID)
    }

    func testMobileLinkedShopRPCDecoderReadsJsonbWrapperContract() throws {
        let shopID = UUID()
        let payload = """
        {
          "ok": true,
          "code": "success",
          "shops": [
            {
              "shop_id": "\(shopID.uuidString)",
              "shop_code": "TASK068E",
              "shop_name": "TASK068E REHEARSAL",
              "role_key": "shop_owner",
              "membership_status": "active",
              "shop_status": "active",
              "can_select": true,
              "can_write": true
            }
          ]
        }
        """.data(using: .utf8)!

        let shops = try MobileLinkedShopRPCDecoder.decode(payload)

        XCTAssertEqual(shops.count, 1)
        XCTAssertEqual(shops.first?.shopID, shopID)
        XCTAssertEqual(shops.first?.name, "TASK068E REHEARSAL")
        XCTAssertEqual(shops.first?.role, "shop_owner")
        for role in ["shop_manager", "viewer", "unknown"] {
            let alternative = String(decoding: payload, as: UTF8.self)
                .replacingOccurrences(of: "shop_owner", with: role)
            let decoded = try MobileLinkedShopRPCDecoder.decode(Data(alternative.utf8))
            XCTAssertEqual(decoded.first?.role, role)
        }
        XCTAssertTrue(shops.first?.isValidSelection == true)
    }

    func testMobileLinkedShopRPCDecoderKeepsLegacyArrayCompatibility() throws {
        let shopID = UUID()
        let payload = """
        [
          {
            "shop_id": "\(shopID.uuidString)",
            "shop_name": "Legacy Array Shop",
            "shop_status": "active",
            "can_select": true,
            "can_write": true
          }
        ]
        """.data(using: .utf8)!

        let shops = try MobileLinkedShopRPCDecoder.decode(payload)

        XCTAssertEqual(shops.count, 1)
        XCTAssertEqual(shops.first?.shopID, shopID)
        XCTAssertEqual(shops.first?.name, "Legacy Array Shop")
    }

    func testMobileLinkedShopRPCDecoderTreatsOkFalseAsBlockingError() throws {
        let payload = """
        {
          "ok": false,
          "code": "unauthorized",
          "shops": []
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try MobileLinkedShopRPCDecoder.decode(payload)) { error in
            XCTAssertEqual(error as? MobileLinkedShopRPCDecoder.DecodeError, .rpcFailed(code: "unauthorized"))
        }
    }

    @MainActor
    func testMultipleLinkedShopsSwitchesSelectedShopAndSyncStoreScopeTogether() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let originalBinding = LocalStoreIdentity(rawValue: "existing-owner-store")
        XCTAssertTrue(bindingStore.saveBinding(
            accountHash: AccountBindingStore.accountHash(for: ownerUserID),
            storeIdentity: originalBinding
        ))
        let alpha = linkedShop(id: UUID(), name: "Alpha")
        let beta = linkedShop(id: UUID(), name: "Beta")
        let contextStore = ShopContextStore(
            fetcher: StaticLinkedShopFetcher(shops: [alpha, beta]),
            selectedStore: selectedStore,
            accountBindingStore: bindingStore,
            now: { Date(timeIntervalSince1970: 30) }
        )

        await contextStore.refresh(ownerUserID: ownerUserID)
        XCTAssertNil(contextStore.context.selectedShop)
        XCTAssertFalse(contextStore.context.syncAllowed)
        XCTAssertFalse(selectedStore.isResolutionReady(
            accountHash: AccountBindingStore.accountHash(for: ownerUserID)
        ))
        contextStore.selectShop(beta.shopID)

        let presentation = InventoryHomeShopContextPresentation.make(context: contextStore.context)
        XCTAssertEqual(contextStore.context.selectedShop?.shopID, beta.shopID)
        XCTAssertEqual(presentation.shopName, "Beta")
        XCTAssertTrue(presentation.showsSwitcher)
        XCTAssertEqual(presentation.activeShopID, beta.shopID)
        XCTAssertEqual(selectedStore.selectedShopID(ownerUserID: ownerUserID), beta.shopID)
        XCTAssertEqual(selectedStore.localStoreIdentity(ownerUserID: ownerUserID).storeId, beta.shopID.uuidString.lowercased())
        XCTAssertTrue(selectedStore.isResolutionReady(
            accountHash: AccountBindingStore.accountHash(for: ownerUserID)
        ))
        XCTAssertEqual(bindingStore.currentBinding?.storeIdentity, originalBinding)
    }

    func testSelectedShopPersistenceIsAccountScoped() {
        let defaults = makeDefaults()
        let store = SelectedShopStore(defaults: defaults)
        let accountA = AccountBindingStore.accountHash(for: UUID())
        let accountB = AccountBindingStore.accountHash(for: UUID())
        let shopA = selectedShop(id: UUID(), name: "Account A Shop")
        let shopB = selectedShop(id: UUID(), name: "Account B Shop")

        store.save(shopA, accountHash: accountA)
        store.save(shopB, accountHash: accountB)

        XCTAssertEqual(store.selectedShop(accountHash: accountA)?.shopID, shopA.shopID)
        XCTAssertEqual(store.selectedShop(accountHash: accountB)?.shopID, shopB.shopID)
    }

    @MainActor
    func testLinkedShopFetchErrorBlocksSyncWithoutSavingAnonymousBinding() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let accountBindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        XCTAssertTrue(selectedStore.markResolutionReady(accountHash: accountHash))
        let contextStore = ShopContextStore(
            fetcher: ThrowingLinkedShopFetcher(),
            selectedStore: selectedStore,
            accountBindingStore: accountBindingStore,
            now: { Date(timeIntervalSince1970: 35) }
        )

        await contextStore.refresh(ownerUserID: ownerUserID)

        XCTAssertFalse(contextStore.context.syncAllowed)
        XCTAssertNil(contextStore.context.selectedShop)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertNil(accountBindingStore.currentBinding)
    }

    @MainActor
    func testLinkedShopFetchErrorNeverClearsExistingOwnerBinding() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let accountBindingStore = AccountBindingStore(defaults: defaults)
        let originalAccountHash = AccountBindingStore.accountHash(for: UUID())
        let originalStore = LocalStoreIdentity(rawValue: "original-shop")
        XCTAssertTrue(accountBindingStore.saveBinding(
            accountHash: originalAccountHash,
            storeIdentity: originalStore
        ))
        let contextStore = ShopContextStore(
            fetcher: ThrowingLinkedShopFetcher(),
            selectedStore: SelectedShopStore(defaults: defaults),
            accountBindingStore: accountBindingStore
        )

        await contextStore.refresh(ownerUserID: ownerUserID)

        XCTAssertFalse(contextStore.context.syncAllowed)
        XCTAssertEqual(accountBindingStore.currentBinding?.accountHash, originalAccountHash)
        XCTAssertEqual(accountBindingStore.currentBinding?.storeIdentity, originalStore)
    }

    @MainActor
    func testColdOfflineRestoresPersistedShopOnlyForVerifiedOwnerBinding() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let persisted = selectedShop(id: UUID(), name: "Offline shop")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(
            accountHash: accountHash,
            storeIdentity: persisted.localStoreIdentity
        ))
        let contextStore = ShopContextStore(
            fetcher: ThrowingLinkedShopFetcher(),
            selectedStore: selectedStore,
            accountBindingStore: bindingStore
        )

        await contextStore.refresh(ownerUserID: ownerUserID)

        XCTAssertEqual(contextStore.context.accountHash, accountHash)
        XCTAssertEqual(contextStore.context.selectedShop, persisted)
        XCTAssertFalse(contextStore.context.syncAllowed)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
    }

    @MainActor
    func testColdOfflineRejectsPersistedShopDuringReplacementJournal() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let persisted = selectedShop(id: UUID(), name: "Pending replacement")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(
            accountHash: accountHash,
            storeIdentity: persisted.localStoreIdentity
        ))
        XCTAssertTrue(bindingStore.beginReplacement(
            accountHash: accountHash,
            storeIdentity: persisted.localStoreIdentity
        ))
        let contextStore = ShopContextStore(
            fetcher: ThrowingLinkedShopFetcher(),
            selectedStore: selectedStore,
            accountBindingStore: bindingStore
        )

        await contextStore.refresh(ownerUserID: ownerUserID)

        XCTAssertNil(contextStore.context.selectedShop)
        XCTAssertFalse(contextStore.context.syncAllowed)
    }

    @MainActor
    func testColdOfflineRejectsPersistedShopDuringUndecodableReplacementJournal() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let persisted = selectedShop(id: UUID(), name: "Corrupt replacement")
        XCTAssertTrue(selectedStore.save(persisted, accountHash: accountHash))
        XCTAssertTrue(bindingStore.saveBinding(
            accountHash: accountHash,
            storeIdentity: persisted.localStoreIdentity
        ))
        defaults.set(Data([0xFF, 0x00]), forKey: "sync.accountBinding.v1.pendingReplacement")
        XCTAssertNil(bindingStore.pendingReplacement)
        XCTAssertTrue(bindingStore.hasPendingReplacementJournal)
        let contextStore = ShopContextStore(
            fetcher: ThrowingLinkedShopFetcher(),
            selectedStore: selectedStore,
            accountBindingStore: bindingStore
        )

        await contextStore.refresh(ownerUserID: ownerUserID)

        XCTAssertNil(contextStore.context.selectedShop)
        XCTAssertFalse(contextStore.context.syncAllowed)
    }

    @MainActor
    func testLateShopRefreshFromPreviousAccountCannotOverwriteCurrentAccount() async throws {
        let ownerA = UUID()
        let ownerB = UUID()
        let shopA = linkedShop(id: UUID(), name: "Shop A")
        let shopB = linkedShop(id: UUID(), name: "Shop B")
        let defaults = makeDefaults()
        let fetcher = DeferredLinkedShopFetcher()
        let contextStore = ShopContextStore(
            fetcher: fetcher,
            selectedStore: SelectedShopStore(defaults: defaults),
            accountBindingStore: AccountBindingStore(defaults: defaults)
        )

        let refreshA = Task { await contextStore.refresh(ownerUserID: ownerA) }
        try await fetcher.waitForCallCount(1)
        let refreshB = Task { await contextStore.refresh(ownerUserID: ownerB) }
        try await fetcher.waitForCallCount(2)
        fetcher.resume(call: 1, shops: [shopB])
        await refreshB.value
        fetcher.resume(call: 0, shops: [shopA])
        await refreshA.value

        XCTAssertEqual(
            contextStore.context.accountHash,
            AccountBindingStore.accountHash(for: ownerB)
        )
        XCTAssertEqual(contextStore.context.selectedShop?.shopID, shopB.shopID)
        XCTAssertNotEqual(contextStore.context.selectedShop?.shopID, shopA.shopID)
    }

    @MainActor
    func testUnresolvedSelectionCannotOverridePermissionRefusalOrCrossAccounts() async throws {
        let ownerUserID = UUID()
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let shopA = linkedShop(id: UUID(), name: "Shop A")
        let shopB = linkedShop(id: UUID(), name: "Shop B")
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        XCTAssertTrue(selectedStore.save(
            SelectedShop(linkedShop: shopA, selectedAt: Date(timeIntervalSince1970: 1)),
            accountHash: accountHash
        ))
        let fetcher = DeferredLinkedShopFetcher()
        let contextStore = ShopContextStore(
            fetcher: fetcher,
            selectedStore: selectedStore,
            accountBindingStore: AccountBindingStore(defaults: defaults)
        )

        let initialRefresh = Task { await contextStore.refresh(ownerUserID: ownerUserID) }
        try await fetcher.waitForCallCount(1)
        fetcher.resume(call: 0, shops: [shopA, shopB])
        await initialRefresh.value

        contextStore.selectShop(shopB.shopID, ownerUserID: UUID())
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash)?.shopID, shopA.shopID)
        let request = Task { await contextStore.refresh(ownerUserID: ownerUserID) }
        try await fetcher.waitForCallCount(2)
        contextStore.selectShop(shopB.shopID, ownerUserID: ownerUserID)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertFalse(contextStore.context.syncAllowed)
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash)?.shopID, shopA.shopID)
        fetcher.fail(call: 1, error: SupabaseTransportClientError.permissionDeniedOrRLS(
            statusCode: 403, code: "42501", message: nil))
        await request.value
        contextStore.selectShop(shopA.shopID)
        contextStore.selectShop(shopB.shopID, ownerUserID: ownerUserID)
        XCTAssertTrue(contextStore.context.linkedShops.isEmpty)
        XCTAssertNil(selectedStore.selectedShop(accountHash: accountHash))
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertFalse(contextStore.context.syncAllowed)
    }

    @MainActor
    func testPickerRevalidatesBWhileAIsSuspendedAndRejectsLateA() async throws {
        try await exerciseSuspendedPicker(.accept)
    }

    @MainActor
    func testPickerRefusalClearsAccessDespiteLatePositiveRefresh() async throws {
        try await exerciseSuspendedPicker(.deny)
    }

    @MainActor
    func testPickerRequiresCurrentOwnerThroughReply() async throws {
        try await exerciseSuspendedPicker(.retired)
    }

    @MainActor
    func testPickerReturnToAInvalidatesSuspendedBAndOriginalA() async throws {
        try await exerciseSuspendedPicker(.returnToA)
    }

    private enum PickerOutcome { case accept, deny, retired, returnToA }

    @MainActor
    private func exerciseSuspendedPicker(_ outcome: PickerOutcome) async throws {
        let owner = UUID()
        let hash = AccountBindingStore.accountHash(for: owner)
        let a = linkedShop(id: UUID(), name: "Shop A")
        let b = linkedShop(id: UUID(), name: "Shop B")
        let defaults = makeDefaults()
        let selected = SelectedShopStore(defaults: defaults)
        XCTAssertTrue(selected.save(SelectedShop(linkedShop: a, selectedAt: Date()), accountHash: hash))
        let fetcher = DeferredLinkedShopFetcher()
        let store = ShopContextStore(fetcher: fetcher, selectedStore: selected,
                                     accountBindingStore: AccountBindingStore(defaults: defaults))
        let initial = Task { await store.refresh(ownerUserID: owner) }
        try await fetcher.waitForCallCount(1)
        fetcher.resume(call: 0, shops: [a, b])
        await initial.value
        let held = Task { await store.refresh(ownerUserID: owner) }
        try await fetcher.waitForCallCount(2)
        XCTAssertNil(store.selectShopFromPicker(b.shopID, ownerUserID: UUID()) { _ in true })
        XCTAssertNil(store.selectShopFromPicker(UUID(), ownerUserID: owner) { $0 == owner })
        @MainActor final class OwnerWitness { var id: UUID? }
        let current = OwnerWitness()
        current.id = owner
        let accepts: @MainActor @Sendable (UUID) -> Bool = { $0 == current.id }
        let switchB = try XCTUnwrap(store.selectShopFromPicker(b.shopID, ownerUserID: owner, ownerIsCurrent: accepts))
        try await fetcher.waitForCallCount(3)
        XCTAssertNil(store.selectShopFromPicker(b.shopID, ownerUserID: owner, ownerIsCurrent: accepts))
        XCTAssertEqual(selected.selectedShopID(ownerUserID: owner), a.shopID)
        XCTAssertFalse(selected.isResolutionReady(accountHash: hash))
        XCTAssertFalse(store.context.syncAllowed)
        if outcome == .returnToA {
            let switchA = try XCTUnwrap(store.selectShopFromPicker(a.shopID, ownerUserID: owner, ownerIsCurrent: accepts))
            try await fetcher.waitForCallCount(4)
            fetcher.resume(call: 3, shops: [a, b])
            await switchA.value
        }
        if outcome == .retired { current.id = nil }
        if outcome == .deny {
            fetcher.fail(call: 2, error: SupabaseTransportClientError.permissionDeniedOrRLS(
                statusCode: 403, code: "42501", message: nil))
        } else {
            fetcher.resume(call: 2, shops: [a, b])
        }
        await switchB.value
        let wanted = outcome == .accept ? b.shopID : outcome == .deny ? nil : a.shopID
        let ready = outcome == .accept || outcome == .returnToA
        XCTAssertEqual(selected.selectedShopID(ownerUserID: owner), wanted)
        XCTAssertEqual(store.context.syncAllowed, ready)
        fetcher.resume(call: 1, shops: [outcome == .returnToA ? b : a])
        await held.value
        XCTAssertEqual(selected.selectedShopID(ownerUserID: owner), wanted)
        XCTAssertEqual(selected.isResolutionReady(accountHash: hash), ready)
        XCTAssertEqual(store.context.syncAllowed, ready)
        if !ready { XCTAssertTrue(store.context.linkedShops.isEmpty) }
        XCTAssertEqual(fetcher.callCount, outcome == .returnToA ? 4 : 3)
    }

    @MainActor
    func testLateSameAccountRefreshCannotOverwriteNewerManualSelection() async throws {
        let ownerUserID = UUID()
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let shopA = linkedShop(id: UUID(), name: "Shop A")
        let shopB = linkedShop(id: UUID(), name: "Shop B")
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        XCTAssertTrue(selectedStore.save(
            SelectedShop(linkedShop: shopA, selectedAt: Date(timeIntervalSince1970: 1)),
            accountHash: accountHash
        ))
        let fetcher = DeferredLinkedShopFetcher()
        let contextStore = ShopContextStore(
            fetcher: fetcher,
            selectedStore: selectedStore,
            accountBindingStore: AccountBindingStore(defaults: defaults)
        )

        let initialRefresh = Task { await contextStore.refresh(ownerUserID: ownerUserID) }
        try await fetcher.waitForCallCount(1)
        fetcher.resume(call: 0, shops: [shopA, shopB])
        await initialRefresh.value

        let staleRefresh = Task { await contextStore.refresh(ownerUserID: ownerUserID) }
        try await fetcher.waitForCallCount(2)
        contextStore.selectShop(shopB.shopID, ownerUserID: ownerUserID)
        fetcher.resume(call: 1, shops: [shopA, shopB])
        await staleRefresh.value

        XCTAssertEqual(contextStore.context.selectedShop?.shopID, shopB.shopID)
        XCTAssertEqual(selectedStore.selectedShop(accountHash: accountHash)?.shopID, shopB.shopID)
    }

    @MainActor
    func testRevokedPersistedShopFallsBackToOnlyRemainingValidShop() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let revokedID = UUID()
        let valid = linkedShop(id: UUID(), name: "Valid")
        selectedStore.save(selectedShop(id: revokedID, name: "Revoked"), accountHash: accountHash)

        let contextStore = ShopContextStore(
            fetcher: StaticLinkedShopFetcher(shops: [
                linkedShop(id: revokedID, name: "Revoked", status: "revoked", selectable: false),
                valid
            ]),
            selectedStore: selectedStore,
            accountBindingStore: AccountBindingStore(defaults: defaults),
            now: { Date(timeIntervalSince1970: 40) }
        )

        await contextStore.refresh(ownerUserID: ownerUserID)
        let presentation = InventoryHomeShopContextPresentation.make(context: contextStore.context)

        XCTAssertEqual(contextStore.context.selectedShop?.shopID, valid.shopID)
        XCTAssertEqual(selectedStore.selectedShopID(ownerUserID: ownerUserID), valid.shopID)
        XCTAssertEqual(presentation.shopName, "Valid")
        XCTAssertFalse(presentation.showsSwitcher)
    }

    @MainActor
    func testRevokedOnlyShopClearsSelectionAndReturnsLegacyPresentation() async {
        let ownerUserID = UUID()
        let defaults = makeDefaults()
        let selectedStore = SelectedShopStore(defaults: defaults)
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let revokedID = UUID()
        selectedStore.save(selectedShop(id: revokedID, name: "Revoked"), accountHash: accountHash)

        let contextStore = ShopContextStore(
            fetcher: StaticLinkedShopFetcher(shops: [
                linkedShop(id: revokedID, name: "Revoked", status: "suspended", selectable: false)
            ]),
            selectedStore: selectedStore,
            accountBindingStore: AccountBindingStore(defaults: defaults),
            now: { Date(timeIntervalSince1970: 50) }
        )

        await contextStore.refresh(ownerUserID: ownerUserID)
        let presentation = InventoryHomeShopContextPresentation.make(context: contextStore.context)

        XCTAssertNil(contextStore.context.selectedShop)
        XCTAssertNil(selectedStore.selectedShopID(ownerUserID: ownerUserID))
        XCTAssertFalse(contextStore.context.syncAllowed)
        XCTAssertFalse(selectedStore.isResolutionReady(accountHash: accountHash))
        XCTAssertNil(presentation.shopName)
        XCTAssertFalse(presentation.showsSwitcher)
    }

    private func linkedShop(
        id: UUID,
        name: String,
        role: String = "owner",
        status: String = "active",
        selectable: Bool = true,
        canWrite: Bool = true
    ) -> LinkedShop {
        LinkedShop(
            shopID: id,
            code: nil,
            name: name,
            role: role,
            status: status,
            selectable: selectable,
            canWrite: canWrite
        )
    }

    private func selectedShop(id: UUID, name: String) -> SelectedShop {
        SelectedShop(
            shopID: id,
            code: nil,
            name: name,
            role: "owner",
            status: "active",
            selectable: true,
            canWrite: true,
            selectedAt: Date(timeIntervalSince1970: 1)
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "ShopContextTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}

private struct StaticLinkedShopFetcher: LinkedShopFetching {
    let shops: [LinkedShop]

    func fetchLinkedShops() async throws -> [LinkedShop] {
        shops
    }
}

private struct ThrowingLinkedShopFetcher: LinkedShopFetching {
    func fetchLinkedShops() async throws -> [LinkedShop] {
        throw MobileLinkedShopRPCDecoder.DecodeError.rpcFailed(code: "unavailable")
    }
}

private struct LocalAvailabilityFailingShopFetcher: LinkedShopFetching {
    let error: SupabaseTransportClientError

    func fetchLinkedShops() async throws -> [LinkedShop] { throw error }
}

@MainActor
private final class DeferredLinkedShopFetcher: LinkedShopFetching {
    private var continuations: [CheckedContinuation<[LinkedShop], Error>?] = []
    var callCount: Int { continuations.count }

    func fetchLinkedShops() async throws -> [LinkedShop] {
        try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func waitForCallCount(_ expected: Int) async throws {
        for _ in 0..<200 {
            if continuations.count >= expected { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw DeferredLinkedShopFetcherError.timedOut
    }

    func fail(call index: Int, error: any Error) {
        guard continuations.indices.contains(index),
              let continuation = continuations[index] else { return }
        continuations[index] = nil
        continuation.resume(throwing: error)
    }

    func resume(call index: Int, shops: [LinkedShop]) {
        guard continuations.indices.contains(index),
              let continuation = continuations[index] else { return }
        continuations[index] = nil
        continuation.resume(returning: shops)
    }
}

private enum DeferredLinkedShopFetcherError: Error {
    case timedOut
}
