import Combine
import Foundation
import Security
import Supabase
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import iOSMerchandiseControl

@MainActor
final class SupabaseAuthLifecycleTests: XCTestCase {
#if DEBUG && targetEnvironment(simulator)
    func testConcreteAuthStoragePublishesLoginRefreshAndLogoutOnMainBeforeFence() async throws {
        let fixture = try AuthLifecycleFixture(sameUserForNewLogin: true)
        let provider = makeConcreteStorageProvider(fixture)
        let fallbackKey = "debug.simulator.\(fixture.storageKey)"
        let publication = AuthDefaultStoragePublicationObservation(keys: [fallbackKey])
        let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard, queue: nil) { _ in publication.recordChanges() }
        defer {
            NotificationCenter.default.removeObserver(observer)
            fixture.transport.releaseRefresh()
            removeConcreteStorageFixtureKeys(fixture.storageKey)
        }
        let client = provider.client
        let generation = provider.authSnapshot.generation
        _ = try await Task.detached {
            try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-default-login"))
        }.value
        XCTAssertEqual(try JSONDecoder().decode(Session.self,
            from: XCTUnwrap(UserDefaults.standard.data(forKey: fallbackKey))).accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(makeConcreteStorageProvider(fixture).client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        let refresh = Task.detached { try await client.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        _ = try await refresh.value
        XCTAssertEqual(try JSONDecoder().decode(Session.self,
            from: XCTUnwrap(UserDefaults.standard.data(forKey: fallbackKey))).accessToken, fixture.refreshed.accessToken)
        XCTAssertEqual(makeConcreteStorageProvider(fixture).client.auth.currentSession?.accessToken, fixture.refreshed.accessToken)
        try await SupabaseAuthService(provider: provider).signOut()
        XCTAssertFalse(provider.acceptsAuthGeneration(generation))
        XCTAssertNil(UserDefaults.standard.data(forKey: fallbackKey))
        XCTAssertNil(makeConcreteStorageProvider(fixture).client.auth.currentSession)
        let events = publication.events(for: fallbackKey)
        XCTAssertGreaterThanOrEqual(events.filter(\.hasValue).count, 2, "Observe actual login and refresh byte transitions")
        XCTAssertTrue(events.contains { !$0.hasValue }, "Observe actual persisted-session removal")
        XCTAssertTrue(events.allSatisfy(\.isMainThread), "Concrete storage must reach Main before holding the auth fence")
    }

    func testConcreteAuthStorageRetiresHeldRefreshAndPublishesWorkerPKCEOnMain() async throws {
        let fixture = try AuthLifecycleFixture(sameUserForNewLogin: true)
        let provider = makeConcreteStorageProvider(fixture)
        let fallbackKey = "debug.simulator.\(fixture.storageKey)"
        let verifierKey = "\(fixture.storageKey)-code-verifier"
        let publication = AuthDefaultStoragePublicationObservation(keys: [fallbackKey, verifierKey])
        let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard, queue: nil) { _ in publication.recordChanges() }
        defer {
            NotificationCenter.default.removeObserver(observer)
            fixture.transport.releaseRefresh()
            removeConcreteStorageFixtureKeys(fixture.storageKey)
        }
        let retired = provider.client
        let retiredGeneration = provider.authSnapshot.generation
        _ = try await Task.detached {
            try await retired.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-default-first-login"))
        }.value
        let refresh = Task.detached { try await retired.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        try await SupabaseAuthService(provider: provider).signOut()
        let current = provider.client
        _ = try await Task.detached {
            try await current.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-default-new-login"))
        }.value
        _ = try await Task.detached { try current.auth.getOAuthSignInURL(provider: .google) }.value
        let verifier = try XCTUnwrap(UserDefaults.standard.data(forKey: verifierKey))
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        _ = try await Task.detached { try retired.auth.getOAuthSignInURL(provider: .google) }.value
        XCTAssertFalse(provider.acceptsAuthGeneration(retiredGeneration))
        XCTAssertEqual(UserDefaults.standard.data(forKey: verifierKey), verifier, "A retired SDK cannot replace the current verifier")
        XCTAssertEqual(try JSONDecoder().decode(Session.self,
            from: XCTUnwrap(UserDefaults.standard.data(forKey: fallbackKey))).accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(makeConcreteStorageProvider(fixture).client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        try await SupabaseAuthService(provider: provider).signOut()
        XCTAssertNil(UserDefaults.standard.data(forKey: fallbackKey))
        XCTAssertNil(UserDefaults.standard.data(forKey: verifierKey))
        XCTAssertNil(makeConcreteStorageProvider(fixture).client.auth.currentSession)
        let verifierEvents = publication.events(for: verifierKey)
        XCTAssertTrue(verifierEvents.contains( where: \.hasValue), "Exercise actual worker PKCE storage")
        XCTAssertTrue(verifierEvents.contains { !$0.hasValue }, "Exercise actual PKCE removal")
        XCTAssertTrue((publication.events(for: fallbackKey) + verifierEvents).allSatisfy(\.isMainThread))
    }

    private func makeConcreteStorageProvider(_ fixture: AuthLifecycleFixture) -> SupabaseClientProvider {
        // Exercise the concrete compatibility storage and its Main-thread defaults publication.
        SupabaseClientProvider(config: fixture.config,
            authStorage: SupabaseAuthLocalStorage(usesSimulatorFallback: true), session: fixture.session,
            autoRefreshToken: false, authRegistry: SupabaseAuthClientRegistry())
    }

    private func removeConcreteStorageFixtureKeys(_ storageKey: String) {
        for key in [storageKey, "\(storageKey)-code-verifier"] {
            try? KeychainLocalStorage().remove(key: key)
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: "debug.simulator.\(key)")
        }
    }

#endif

    func testNativeKeychainFailureStatusRemainsDistinguishableFromAbsence() throws {
        XCTAssertTrue(try SupabaseAuthLocalStorage.keychainOperationFoundItem(errSecSuccess))
        XCTAssertFalse(try SupabaseAuthLocalStorage.keychainOperationFoundItem(errSecItemNotFound))
        for status in [errSecInteractionNotAllowed, errSecMissingEntitlement, errSecAuthFailed, errSecDecode] {
            XCTAssertThrowsError(try SupabaseAuthLocalStorage.keychainOperationFoundItem(status)) { error in
                let securityFailure = error as NSError
                XCTAssertEqual(securityFailure.domain, NSOSStatusErrorDomain)
                XCTAssertEqual(securityFailure.code, Int(status))
            }
        }
    }

    func testConcurrentExpiredSessionConsumersOfOneProjectShareARefresh() async throws {
        continueAfterFailure = false
        let fixture = try AuthLifecycleFixture(expiredOriginal: true)
        let first = Task { try await fixture.provider.client.auth.session }
        defer { first.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let secondEntered = expectation(description: "The second caller requests the same project's SDK session")
        let second = Task {
            secondEntered.fulfill()
            return try await fixture.makeProvider().client.auth.session
        }
        defer { second.cancel() }
        await fulfillment(of: [secondEntered], timeout: 3)
        fixture.transport.releaseRefresh()
        let firstSession = try await first.value
        let secondSession = try await second.value
        XCTAssertEqual(firstSession.accessToken, fixture.refreshed.accessToken)
        XCTAssertEqual(secondSession.accessToken, fixture.refreshed.accessToken)
        XCTAssertEqual(fixture.transport.refreshRequestCount, 1)
    }

    func testCanonicalSessionRemovalRejectsHeldRefreshAndPreservesFreshSameAccountLogin() async throws {
        continueAfterFailure = false
        let fixture = try AuthLifecycleFixture(sameUserForNewLogin: true)
        let service = fixture.makeNativeSignInService()
        let snapshot = fixture.provider.authSnapshot
        let viewModel = SupabaseAuthViewModel(authService: service)
        XCTAssertTrue(viewModel.isSignedIn)
        let signedOut = expectation(description: "The canonical SDK event reached the current view model")
        let observation = viewModel.$state.filter { $0 == .signedOut }.prefix(1).sink { _ in signedOut.fulfill() }
        defer { observation.cancel() }

        let refresh = Task { try await snapshot.client.auth.refreshSession() }
        defer {
            fixture.transport.releaseRefresh()
            refresh.cancel()
        }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.rejectUserReadAsMissingSession()
        do {
            _ = try await snapshot.client.auth.user()
            XCTFail("The SDK must classify the canonical session denial")
        } catch AuthError.sessionMissing {}
        await fulfillment(of: [signedOut], timeout: 3)
        XCTAssertNil(try fixture.storage.retrieve(key: fixture.storageKey))

        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertNil(try fixture.storage.retrieve(key: fixture.storageKey), "No session write may follow canonical cleanup in this generation")
        XCTAssertFalse(fixture.provider.acceptsAuthGeneration(snapshot.generation))
        XCTAssertNil(service.currentSession)
        XCTAssertFalse(viewModel.isSignedIn)

        let replacement = try await service.signInWithGoogle()
        XCTAssertNotEqual(replacement.generation, snapshot.generation)
        XCTAssertEqual(replacement.info.userID, fixture.original.user.id)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken,
                       fixture.newLogin.accessToken)
    }

    func testCanonicalRevocationFromRetiredClientCannotRemoveNewSameAccountLogin() async throws {
        continueAfterFailure = false
        let fixture = try AuthLifecycleFixture(sameUserForNewLogin: true)
        let service = fixture.makeNativeSignInService()
        let retired = fixture.provider.authSnapshot
        let oldRefresh = Task { try await retired.client.auth.refreshSession() }
        defer { oldRefresh.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let replacement = try await service.signInWithGoogle()
        XCTAssertEqual(replacement.info.userID, fixture.original.user.id)
        XCTAssertNotEqual(replacement.generation, retired.generation)
        XCTAssertTrue(fixture.transport.rejectRefreshAsRevoked())
        do {
            _ = try await oldRefresh.value
            XCTFail("The revoked refresh must be rejected")
        } catch AuthError.sessionMissing {
            // The SDK recognizes the denial using the request's original client.
        }
        XCTAssertEqual(service.currentSession?.userID, fixture.newLogin.user.id)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken,
                       fixture.newLogin.accessToken)
    }

#if DEBUG && targetEnvironment(simulator)
    func testNativeKeychainAbsenceAllowsReadAndRepeatRemovalWithoutFallback() throws {
        let storage = SupabaseAuthLocalStorage(usesSimulatorFallback: false)
        let key = "sb-auth-absence-\(UUID().uuidString.lowercased())-auth-token"
        defer { try? storage.remove(key: key) }
        XCTAssertNil(try storage.retrieve(key: key))
        XCTAssertNoThrow(try storage.remove(key: key))
        let value = Data("synthetic Keychain witness".utf8)
        try storage.store(key: key, value: value)
        XCTAssertEqual(try storage.retrieve(key: key), value)
        try storage.remove(key: key)
        XCTAssertNil(try storage.retrieve(key: key))
        XCTAssertNoThrow(try storage.remove(key: key))
    }

    func testFreshNativeKeychainAllowsInteractiveLoginAndRepeatedLogoutAcrossRestart() async throws {
        let fixture = try AuthLifecycleFixture()
        let storage = SupabaseAuthLocalStorage(usesSimulatorFallback: false)
        defer { try? storage.remove(key: fixture.storageKey) }
        let provider = makeConcreteAuthProvider(fixture, storage: storage)
        let service = SupabaseAuthService(provider: provider, googleSignIn: { client, _ in
            try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-native-login"))
        })

        let login = try await service.signInWithGoogle()
        XCTAssertEqual(login.info.userID, fixture.newLogin.user.id)
        XCTAssertEqual(makeConcreteAuthProvider(fixture, storage: storage).client.auth.currentSession?.user.id,
                       fixture.newLogin.user.id)
        try await service.signOut()
        try await service.signOut()
        XCTAssertEqual(fixture.transport.logoutScopes, ["local"])
        XCTAssertNil(try storage.retrieve(key: fixture.storageKey))
        XCTAssertNil(makeConcreteAuthProvider(fixture, storage: storage).client.auth.currentSession)
    }

    func testOrdinarySimulatorDiscardsHistoricalMirrorAndReopensOnlyFromKeychain() async throws {
        let fixture = try AuthLifecycleFixture()
        let defaults = UserDefaults.standard
        let mirror = "debug.simulator.\(fixture.storageKey)"
        let unrelated = "auth-neighbor-\(UUID().uuidString)"
        let nativeStorage = SupabaseAuthLocalStorage(usesSimulatorFallback: false)
        defer {
            try? nativeStorage.remove(key: fixture.storageKey)
            defaults.removeObject(forKey: mirror)
            defaults.removeObject(forKey: unrelated)
        }
        defaults.set(try JSONEncoder().encode(fixture.original), forKey: mirror)
        defaults.set(12, forKey: unrelated)
        XCTAssertEqual(nativeSessionKeychainStatus(fixture.storageKey), errSecItemNotFound)
        XCTAssertNotNil(defaults.data(forKey: mirror))

        let ordinaryProvider = {
            SupabaseClientProvider(config: fixture.config, session: fixture.session,
                                   autoRefreshToken: false, authRegistry: SupabaseAuthClientRegistry())
        }
        let first = ordinaryProvider()
        XCTAssertNil(first.client.auth.currentSession, "An orphaned simulator mirror has no ordinary authority")
        XCTAssertNil(defaults.data(forKey: mirror))

        let service = SupabaseAuthService(provider: first, googleSignIn: { client, _ in
            try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-native-login"))
        })
        _ = try await service.signInWithGoogle()
        XCTAssertEqual(nativeSessionKeychainStatus(fixture.storageKey), errSecSuccess)
        XCTAssertNil(defaults.data(forKey: mirror), "An ordinary login must not duplicate the Keychain session")
        XCTAssertEqual(ordinaryProvider().client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(defaults.integer(forKey: unrelated), 12)
    }

    func testOfflineRefreshKeepsStoredSessionUntilCanonicalRevocationClearsBothStoresAcrossRestart() async throws {
        continueAfterFailure = false
        let fixture = try AuthLifecycleFixture()
        let storage = SupabaseAuthLocalStorage(usesSimulatorFallback: true)
        let mirrorKey = "debug.simulator.\(fixture.storageKey)"
        defer { try? storage.remove(key: fixture.storageKey) }
        let provider = makeConcreteAuthProvider(fixture, storage: storage)
        let service = SupabaseAuthService(provider: provider)
        let client = provider.client
        _ = try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-native-login"))
        let viewModel = SupabaseAuthViewModel(authService: service)
        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(nativeSessionKeychainStatus(fixture.storageKey), errSecSuccess)
        XCTAssertTrue(UserDefaults.standard.object(forKey: mirrorKey) != nil)

        fixture.transport.setRefreshOffline(true)
        do {
            _ = try await client.auth.refreshSession()
            XCTFail("The offline refresh must report the transport failure")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertEqual(service.currentSession?.userID, fixture.newLogin.user.id)
        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(nativeSessionKeychainStatus(fixture.storageKey), errSecSuccess)
        XCTAssertTrue(UserDefaults.standard.object(forKey: mirrorKey) != nil)

        fixture.transport.setRefreshOffline(false)
        let signedOut = expectation(description: "The SDK canonical denial publishes local sign-out")
        let observation = viewModel.$state.filter { $0 == .signedOut }.prefix(1).sink { _ in signedOut.fulfill() }
        defer { observation.cancel() }
        let refresh = Task { try await client.auth.refreshSession() }
        defer { refresh.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        XCTAssertTrue(fixture.transport.rejectRefreshAsRevoked())
        do {
            _ = try await refresh.value
            XCTFail("A canonical revocation cannot yield a renewed session")
        } catch AuthError.sessionMissing {
            // The SDK recognizes the ordinary versioned GoTrue denial.
        }
        await fulfillment(of: [signedOut], timeout: 3)
        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertNil(viewModel.localMutationOwnerUserID)
        XCTAssertNil(service.currentSession)
        XCTAssertEqual(nativeSessionKeychainStatus(fixture.storageKey), errSecItemNotFound)
        XCTAssertFalse(UserDefaults.standard.object(forKey: mirrorKey) != nil)
        XCTAssertNil(makeConcreteAuthProvider(fixture, storage: storage).client.auth.currentSession)
    }

    func testCanonicalRevocationBlocksColdRestoreWithFailedKeychainOrLegacyDeletion() async throws {
        for (failedKeyIsLegacy, primaryWritable) in [(false, true), (true, true), (false, false), (true, false)] {
            let fixture = try AuthLifecycleFixture(sameUserForNewLogin: true)
            let directories = try AuthInvalidationTestDirectories(primaryWritable: primaryWritable)
            addTeardownBlock { directories.remove() }
            let legacyKey = "supabase.session"
            let verifierKey = "\(fixture.storageKey)-code-verifier"
            let keys = [fixture.storageKey, legacyKey, verifierKey]
            let storage = FaultedNativeAuthStorage()
            defer {
                storage.failDeletion(of: nil)
                for key in keys { try? storage.remove(key: key) }
            }
            if !primaryWritable {
                XCTAssertThrowsError(try Data().write(to: directories.primary.appendingPathComponent("write-check"), options: .atomic))
            }
            var expired = fixture.original
            expired.expiresAt = Date().timeIntervalSince1970 - 60
            let original = try JSONEncoder().encode(expired)
            try storage.store(key: fixture.storageKey, value: original)
            let makeProvider = {
                SupabaseClientProvider(config: fixture.config, authStorage: storage, session: fixture.session,
                    autoRefreshToken: false, authRegistry: directories.makeRegistry())
            }
            let first = makeProvider()
            let revokedGeneration = first.authSnapshot.generation
            let remote = SupabaseTransportClient(clientProvider: first)
            let refresh = Task { () -> (any Error)? in
                do { _ = try await remote.authenticatedUserID(); return nil }
                catch { return error }
            }
            defer {
                fixture.transport.releaseRefresh()
                refresh.cancel()
            }
            await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)

            // Seed migration inputs after the request is held so SDK startup cannot consume them first.
            let failedKey = failedKeyIsLegacy ? legacyKey : fixture.storageKey
            try storage.store(key: legacyKey, value: original)
            try storage.store(key: verifierKey, value: Data("synthetic-verifier".utf8))
            storage.failDeletion(of: failedKey)
            XCTAssertTrue(fixture.transport.rejectRefreshAsRevoked())
            let rejection = await refresh.value
            guard case .sessionMissing? = rejection as? SupabaseTransportClientError else {
                return XCTFail("The live transport must preserve the current canonical sessionMissing")
            }
            XCTAssertFalse(first.acceptsAuthGeneration(revokedGeneration))
            XCTAssertEqual(try storage.retrieve(key: failedKey), original, "Verify that a genuine stored value remains after the injected deletion error")
            XCTAssertNil(try storage.retrieve(key: failedKeyIsLegacy ? fixture.storageKey : legacyKey))
            XCTAssertNil(try storage.retrieve(key: verifierKey))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directories.fallback.path).count,
                primaryWritable ? 0 : 1, "A read-only primary requires a separate durable denial")

            let reopened = makeProvider()
            let service = SupabaseAuthService(provider: reopened, googleSignIn: { client, _ in
                try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-replacement"))
            })
            let failure = failedKeyIsLegacy ? "Cold restore must reject the retained migration alias"
                : "Cold restore must reject the retained current Keychain item"
            XCTAssertNil(reopened.client.auth.currentSession, failure)
            XCTAssertFalse(reopened.acceptsAuthGeneration(reopened.authSnapshot.generation))
            let viewModel = SupabaseAuthViewModel(authService: service)
            let restored = expectation(description: "Cold absence resolves for presentation")
            let observation = viewModel.$hasResolvedInitialSession.filter { $0 }.prefix(1).sink { _ in restored.fulfill() }
            defer { observation.cancel() }
            await fulfillment(of: [restored], timeout: 3)
            XCTAssertTrue(viewModel.requiresSignInForPresentation)

            storage.failDeletion(of: nil)
            let replacement = try await service.signInWithGoogle()
            XCTAssertEqual(replacement.info.userID, fixture.original.user.id)
            XCTAssertNil(try storage.retrieve(key: legacyKey))
            XCTAssertNil(try storage.retrieve(key: verifierKey))
            XCTAssertEqual(makeProvider().client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directories.fallback.path).isEmpty)
        }
    }

    func testMirrorAbsenceCannotQualifyUnrecordedLogoutWithInaccessibleKeychain() async throws {
        let directories = try AuthInvalidationTestDirectories(primaryWritable: false, fallbackWritable: false)
        addTeardownBlock { directories.remove() }
        let fixture = try AuthLifecycleFixture()
        let key = fixture.storageKey
        let mirror = "debug.simulator.\(key)"
        let native = SupabaseAuthLocalStorage(usesSimulatorFallback: false)
        let mirrored = SupabaseAuthLocalStorage(usesSimulatorFallback: true,
            keychainFailureForTesting: errSecInteractionNotAllowed)
        defer {
            try? native.remove(key: key)
            UserDefaults.standard.removeObject(forKey: mirror)
        }
        let original = try JSONEncoder().encode(fixture.original)
        try native.store(key: key, value: original)
        UserDefaults.standard.set(original, forKey: mirror)
        XCTAssertEqual(try mirrored.retrieve(key: key), original, "Compatibility admission sees the mirror during Keychain unavailability")
        XCTAssertThrowsError(try mirrored.isAbsentAfterRemoval(key: key)) { error in
            let failure = error as NSError
            XCTAssertEqual(failure.domain, NSOSStatusErrorDomain)
            XCTAssertEqual(failure.code, Int(errSecInteractionNotAllowed))
        }
        let provider = SupabaseClientProvider(config: fixture.config, authStorage: mirrored, session: fixture.session,
            autoRefreshToken: false, authRegistry: directories.makeRegistry())
        let service = SupabaseAuthService(provider: provider)
        do { try await service.signOut(); XCTFail("Removing only a mirror cannot qualify durable logout") }
        catch is SupabaseAuthOperationFailure { }
        XCTAssertEqual(fixture.transport.requestCount, 0)
        XCTAssertNil(UserDefaults.standard.object(forKey: mirror))
        XCTAssertEqual(nativeSessionKeychainStatus(key), errSecSuccess)
        XCTAssertNil(service.currentSession)
        XCTAssertNil(service.localIdentityReadWitness)
        XCTAssertFalse(service.acceptsAuthGeneration(service.authGeneration))
    }

    private func makeConcreteAuthProvider(_ fixture: AuthLifecycleFixture,
                                          storage: SupabaseAuthLocalStorage) -> SupabaseClientProvider {
        SupabaseClientProvider(config: fixture.config, authStorage: storage, session: fixture.session,
                               autoRefreshToken: false, authRegistry: SupabaseAuthClientRegistry())
    }

    private func nativeSessionKeychainStatus(_ key: String) -> OSStatus {
        SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "supabase.gotrue.swift",
            kSecAttrAccount as String: key,
        ] as CFDictionary, nil)
    }
#endif

    func testRealDeviceAuthorizationPublicationOccursOnMainActorBeforeObservedDefaultsWrite() async throws {
        let fixture = try AuthLifecycleFixture()
        _ = try await fixture.provider.client.auth.session
        let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
        defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
        let observation = DeviceAuthorizationPublicationObservation()
        let service = ShopDeviceRegistrationService(clientProvider: fixture.provider,
            authorizationPublicationObserver: { observation.record($0) })
        let first = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_THREAD_FIRST_ACTIVE", force: true) }
        await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
        fixture.transport.releaseDeviceStatus()
        let firstActive = await first.value
        XCTAssertTrue(firstActive.canWrite)
        let refused = await service.currentOwnerDeviceStatus(reason: "TASK144_THREAD_PUBLICATION", force: true)
        XCTAssertEqual(refused.status, "revoked")
        XCTAssertFalse(refused.canWrite)
        XCTAssertEqual(observation.values, [true],
            "The real actor service must publish observed authorization defaults on MainActor; a worker lease cannot synchronously wait on the UI lease reader")
        XCTAssertTrue(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
    }

    func testHealthyCacheReadDoesNotSupersedeAnAdmittedHeldDeviceStatusRPC() async throws {
        let fixture = try AuthLifecycleFixture()
        _ = try await fixture.provider.client.auth.session
        let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
        defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
        let service = ShopDeviceRegistrationService(clientProvider: fixture.provider)
        let initial = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_HTTP_FIRST", force: true) }
        await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
        fixture.transport.releaseDeviceStatus()
        let active = await initial.value
        XCTAssertTrue(active.canWrite)
        let held = expectation(description: "Actual later device RPC admitted and held")
        fixture.transport.holdNextDeviceStatus(active: false, entered: held)
        let admitted = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_HTTP_REVOKED", force: true) }
        await fulfillment(of: [held], timeout: 3)
        let cached = await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_READ_DURING_HTTP", force: false)
        XCTAssertEqual(cached, active)
        XCTAssertEqual(fixture.transport.deviceStatusRequestCount, 2, "Healthy cache must add no RPC")
        fixture.transport.releaseDeviceStatus()
        let revoked = await admitted.value
        XCTAssertEqual(revoked.status, "revoked", "A read-only healthy cache lookup must not retire genuine HTTP admission")
        XCTAssertFalse(revoked.canWrite)
        XCTAssertTrue(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
    }

    func testEarlierActiveDeviceStatusCannotEraseLaterRevocationOrGrantReturnedAuthority() async throws {
        let fixture = try AuthLifecycleFixture()
        _ = try await fixture.provider.client.auth.session
        let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
        defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
        let service = ShopDeviceRegistrationService(clientProvider: fixture.provider)
        let oldActive = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_HELD_ACTIVE", force: true) }
        await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
        let revoked = await service.currentOwnerDeviceStatus(reason: "TASK144_LATER_REVOKED", force: true)
        XCTAssertEqual(revoked.status, "revoked")
        XCTAssertFalse(revoked.canWrite)
        XCTAssertTrue(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
        fixture.transport.releaseDeviceStatus()
        let stale = await oldActive.value
        XCTAssertNotEqual(stale.status, "active", "The obsolete RPC return value must not grant authority either")
        XCTAssertFalse(stale.canWrite)
        let reopenedDefaults = UserDefaults()
        XCTAssertTrue(SelectedShopStore(defaults: reopenedDefaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash), "A fresh store reader must retain the device revocation")
        let cached = await service.currentOwnerDeviceStatus(reason: "TASK144_CURRENT_SNAPSHOT", force: false)
        XCTAssertEqual(cached.status, "revoked")
        XCTAssertEqual(cached.checkedAt, revoked.checkedAt)
        XCTAssertEqual(fixture.transport.deviceStatusRequestCount, 2)
        let fresh = await service.currentOwnerDeviceStatus(reason: "TASK144_FRESH_ACTIVE_AFTER_REVOKED", force: true)
        XCTAssertEqual(fresh.status, "active")
        XCTAssertTrue(fresh.canWrite)
        XCTAssertFalse(SelectedShopStore(defaults: reopenedDefaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash), "A genuinely new admission may restore this exact device")
        XCTAssertEqual(fixture.transport.deviceStatusRequestCount, 3)
    }

    func testCancelledHeldDeviceStatusCannotClearConfirmedRevocation() async throws {
        let fixture = try AuthLifecycleFixture()
        _ = try await fixture.provider.client.auth.session
        let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
        defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
        let service = ShopDeviceRegistrationService(clientProvider: fixture.provider)
        let cancelled = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_CANCELLED_ACTIVE", force: true) }
        await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
        let revoked = await service.currentOwnerDeviceStatus(reason: "TASK144_REVOCATION_BEFORE_CANCEL", force: true)
        XCTAssertEqual(revoked.status, "revoked")
        cancelled.cancel()
        fixture.transport.releaseDeviceStatus()
        let returned = await cancelled.value
        XCTAssertFalse(returned.canWrite)
        XCTAssertNotEqual(returned.status, "active")
        XCTAssertTrue(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
        let cached = await service.currentOwnerDeviceStatus(reason: "TASK144_CANCELLED_CURRENT_SNAPSHOT", force: false)
        XCTAssertEqual(cached.status, "revoked")
        XCTAssertEqual(cached.checkedAt, revoked.checkedAt)
    }

    func testCatalogDeviceStatusDenialDoesNotFallbackToOffline() async throws {
        for (status, data, expected) in [(403, #"{"code":"42501","message":"permission denied"}"#, "blocked"),
                                         (403, "Forbidden", "blocked"),
                                         (401, #"{"code":"PGRST301","message":"expired"}"#, "unauthorized")] {
            let fixture = try AuthLifecycleFixture()
            _ = try await fixture.provider.client.auth.session
            let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
            defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
            let service = ShopDeviceRegistrationService(clientProvider: fixture.provider)
            let first = Task { await service.currentOwnerDeviceStatus(reason: "catalog_preview", force: true) }
            await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
            fixture.transport.rejectDeviceStatus(status: status, data: Data(data.utf8))
            let result = await first.value
            XCTAssertFalse(result.canWrite)
            XCTAssertEqual(result.status, expected)
            XCTAssertEqual(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
                shopID: scope.shopID, deviceIdentityHash: scope.deviceHash), status == 403)
        }
    }

    func testCachedActiveDeviceStatusCannotOverrideExternalRevocationAndFreshAdmissionCanRestore() async throws {
        let fixture = try AuthLifecycleFixture()
        _ = try await fixture.provider.client.auth.session
        let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
        defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
        let service = ShopDeviceRegistrationService(clientProvider: fixture.provider)
        let first = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_FIRST_ACTIVE", force: true) }
        await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
        fixture.transport.releaseDeviceStatus()
        let active = await first.value
        XCTAssertEqual(active.status, "active"); XCTAssertTrue(active.canWrite)
        let healthyCache = await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_HEALTHY", force: false)
        XCTAssertEqual(healthyCache, active)
        XCTAssertEqual(fixture.transport.deviceStatusRequestCount, 1, "Unchanged authority should reuse its healthy cache offline")
        let external = ShopDeviceRegistrationService(clientProvider: fixture.provider)
        let revoked = await external.currentOwnerDeviceStatus(reason: "TASK144_EXTERNAL_INSTANCE_REVOKED", force: true)
        XCTAssertEqual(revoked.status, "revoked")
        XCTAssertTrue(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
        let cachedAfterDenial = await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_AFTER_REVOCATION", force: false)
        XCTAssertFalse(cachedAfterDenial.canWrite, "A writable TTL cache cannot override a current durable denial")
        XCTAssertNotEqual(cachedAfterDenial.status, "active")
        XCTAssertEqual(fixture.transport.deviceStatusRequestCount, 2, "Known durable denial must be enforced without an online request")
        XCTAssertTrue(SelectedShopStore(defaults: UserDefaults()).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
        let fresh = await service.currentOwnerDeviceStatus(reason: "TASK144_EXPLICIT_NEW_ACTIVE", force: true)
        XCTAssertTrue(fresh.canWrite); XCTAssertEqual(fresh.status, "active")
        XCTAssertFalse(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: scope.accountHash,
            shopID: scope.shopID, deviceIdentityHash: scope.deviceHash))
        let freshCached = await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_FRESH_RESTORED", force: false)
        XCTAssertEqual(freshCached, fresh)
        XCTAssertEqual(fixture.transport.deviceStatusRequestCount, 3)
    }

    func testDeviceCacheCannotReuseAuthorityAcrossAccountBindingOrInstallChange() async throws {
        for mismatch in ["account", "binding", "device"] {
            let fixture = try AuthLifecycleFixture()
            _ = try await fixture.provider.client.auth.session
            let scope = try makeDeviceStatusStandardSelection(owner: fixture.original.user.id)
            defer { scope.restore(); fixture.transport.releaseDeviceStatus() }
            let suite = "Task144DeviceCache.\(UUID().uuidString)"
            let deviceDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { deviceDefaults.removePersistentDomain(forName: suite) }
            deviceDefaults.set(try DeviceInstallIDStore().requireDeviceInstallID(), forKey: "shop.device.install.id")
            let service = ShopDeviceRegistrationService(clientProvider: fixture.provider,
                installIDStore: DeviceInstallIDStore(defaults: deviceDefaults))
            let first = Task { await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_SCOPE_FIRST", force: true) }
            await fulfillment(of: [fixture.transport.deviceStatusStarted], timeout: 3)
            fixture.transport.releaseDeviceStatus()
            let original = await first.value
            XCTAssertTrue(original.canWrite)
            if mismatch == "account" {
                SelectedShopStore().noteActiveAccount(AccountBindingStore.accountHash(for: UUID()))
            } else if mismatch == "binding" {
                XCTAssertTrue(AccountBindingStore().saveBinding(accountHash: scope.accountHash, storeIdentity: .anonymous))
            } else {
                deviceDefaults.set(UUID().uuidString.lowercased(), forKey: "shop.device.install.id")
            }
            let changed = await service.currentOwnerDeviceStatus(reason: "TASK144_CACHE_SCOPE_CHANGED", force: false)
            XCTAssertFalse(changed.canWrite, "A cached authorization belongs only to the admitted account/binding/install")
            XCTAssertNotEqual(changed, original)
        }
    }

    private func makeDeviceStatusStandardSelection(owner: UUID) throws -> (accountHash: String, shopID: UUID, deviceHash: String, restore: () -> Void) {
        let defaults = UserDefaults.standard
        let accountHash = AccountBindingStore.accountHash(for: owner)
        let shopID = UUID()
        let deviceHash = DeviceInstallIDStore.identityHash(for: try DeviceInstallIDStore().requireDeviceInstallID())
        let keys = ["mobile.shopContext.activeAccountHash.v1", "sync.accountBinding.v1",
                    "mobile.shopContext.selected.v1.account.\(accountHash)",
                    "mobile.shopContext.resolved.v1.account.\(accountHash)",
                    "mobile.shopContext.localDeviceDenied.v1.\(accountHash).\(shopID.uuidString.lowercased()).\(deviceHash)",
                    SelectedShopStore.localAuthorizationRevisionKey]
        // Only known admission keys are retained in memory and restored; no
        // private configuration/session or unrelated defaults are enumerated.
        let previous = keys.map { defaults.object(forKey: $0) }
        let selected = SelectedShop(shopID: shopID, code: "TASK144", name: "Controlled device status",
            role: "owner", status: "active", selectable: true, canWrite: true)
        let store = SelectedShopStore()
        store.noteActiveAccount(accountHash)
        XCTAssertTrue(store.save(selected, accountHash: accountHash))
        XCTAssertTrue(AccountBindingStore().saveBinding(accountHash: accountHash, storeIdentity: selected.localStoreIdentity))
        return (accountHash, shopID, deviceHash, {
            Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
                for (index, key) in keys.enumerated() {
                    if let old = previous[index] { defaults.set(old, forKey: key) }
                    else { defaults.removeObject(forKey: key) }
                }
            }
            for (index, key) in keys.enumerated() {
                XCTAssertEqual(defaults.object(forKey: key) as? NSObject, previous[index] as? NSObject)
            }
        })
    }

    func testTransportRefresh500KeepsStructuredTransientFailure() async throws {
        let fixture = try AuthLifecycleFixture(refreshStatus: 500, expiredOriginal: true)
        let remote = SupabaseTransportClient(clientProvider: fixture.provider)
        let request = Task { () -> AutomaticSyncFailure? in
            do { _ = try await remote.authenticatedUserID(); return nil }
            catch { return AutomaticSyncFailure.classify(error) }
        }
        defer { request.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        let observedFailure = await request.value
        let failure = try XCTUnwrap(observedFailure)
        XCTAssertEqual(failure.disposition, .transient)
        XCTAssertEqual(failure.category, .server)
        XCTAssertEqual(failure.httpStatus, 500)
        XCTAssertEqual(SupabaseAuthService(provider: fixture.provider).currentSession?.userID, fixture.original.user.id)
    }

    func testTransportRefresh401KeepsActualAuthenticationDenialStatus() async throws {
        for primaryWritable in [true, false] {
            try await assertTransportRefresh401KeepsDenial(primaryWritable: primaryWritable)
        }
    }

    private func assertTransportRefresh401KeepsDenial(primaryWritable: Bool) async throws {
        let directories = try AuthInvalidationTestDirectories(primaryWritable: primaryWritable)
        addTeardownBlock { directories.remove() }
        let fixture = try AuthLifecycleFixture(refreshStatus: 401, expiredOriginal: true,
            invalidationDirectory: directories.primary, fallbackInvalidationDirectory: directories.fallback)
        let provider = fixture.provider
        let service = SupabaseAuthService(provider: provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        let generation = service.authGeneration
        let storedSession = try fixture.storage.retrieve(key: fixture.storageKey)
        let requiresSignIn = expectation(description: "Typed current-generation refresh denial reaches the existing auth lifecycle")
        let observation = viewModel.$state.filter { $0 == .failed(.sessionMissing) }.prefix(1).sink { _ in requiresSignIn.fulfill() }
        defer { observation.cancel() }
        let remote = SupabaseTransportClient(clientProvider: provider)
        let request = Task { () -> AutomaticSyncFailure? in
            do { _ = try await remote.authenticatedUserID(); return nil }
            catch { return AutomaticSyncFailure.classify(error) }
        }
        defer { request.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        let observedFailure = await request.value
        let failure = try XCTUnwrap(observedFailure)
        XCTAssertEqual(failure.disposition, .stable)
        XCTAssertEqual(failure.category, .authentication)
        XCTAssertEqual(failure.httpStatus, 401)
        await fulfillment(of: [requiresSignIn], timeout: 3)
        XCTAssertEqual(viewModel.state, .failed(.sessionMissing), "A real 401 requires authentication without manufacturing signedOut")
        XCTAssertTrue(viewModel.requiresSignInForPresentation)
        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertNil(viewModel.localMutationOwnerUserID)
        XCTAssertFalse(service.acceptsAuthGeneration(generation))
        XCTAssertEqual(try fixture.storage.retrieve(key: fixture.storageKey), storedSession,
            "A typed denial retires authority but preserves the SDK credentials; this is not a synthetic logout")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directories.fallback.path).count,
            primaryWritable ? 0 : 1)
        let reopened = SupabaseClientProvider(config: fixture.config, authStorage: fixture.storage, session: fixture.session,
            autoRefreshToken: false, authRegistry: directories.makeRegistry())
        XCTAssertNil(reopened.client.auth.currentSession, "A retained session cannot regain authority after a typed denial")
    }

    func testTransportRefresh401VerifiesPurgeWhenDenialRecordCannotBeWritten() async throws {
        for deletionFails in [false, true] {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
            defer {
                try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                try? files.removeItem(at: directory)
            }
            XCTAssertThrowsError(try Data().write(to: directory.appendingPathComponent("write-check"), options: .atomic))
            let fixture = try AuthLifecycleFixture(refreshStatus: 401, expiredOriginal: true, invalidationDirectory: directory)
            let service = SupabaseAuthService(provider: fixture.provider)
            let viewModel = SupabaseAuthViewModel(authService: service)
            let generation = service.authGeneration
            let lifecycleFailed = expectation(description: "The current typed denial reaches the lifecycle")
            let observation = viewModel.$state.filter { state in
                if case .failed = state { return true }
                return false
            }.prefix(1).sink { _ in lifecycleFailed.fulfill() }
            defer { observation.cancel() }
            let remote = SupabaseTransportClient(clientProvider: fixture.provider)
            let request = Task { () -> AutomaticSyncFailure? in
                do { _ = try await remote.authenticatedUserID(); return nil }
                catch { return AutomaticSyncFailure.classify(error) }
            }
            defer { request.cancel(); fixture.transport.releaseRefresh() }
            await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
            let verifierKey = "\(fixture.storageKey)-code-verifier"
            let original = try XCTUnwrap(fixture.storage.retrieve(key: fixture.storageKey))
            try fixture.storage.store(key: "supabase.session", value: original)
            try fixture.storage.store(key: verifierKey, value: Data([1]))
            if deletionFails { fixture.storage.failRemoval(key: fixture.storageKey) }
            fixture.transport.releaseRefresh()

            let observedFailure = await request.value
            XCTAssertEqual(observedFailure?.httpStatus, 401)
            await fulfillment(of: [lifecycleFailed], timeout: 3)
            XCTAssertTrue(viewModel.requiresSignInForPresentation)
            XCTAssertNil(viewModel.localMutationOwnerUserID)
            XCTAssertFalse(service.acceptsAuthGeneration(generation))
            XCTAssertNil(try fixture.storage.retrieve(key: "supabase.session"), "Fallback must purge the legacy session")
            XCTAssertNil(try fixture.storage.retrieve(key: verifierKey), "Fallback must purge the pending verifier")
            if deletionFails {
                XCTAssertEqual(viewModel.state, .failed(.unknown(message: "Local session removal failed")))
                XCTAssertEqual(try fixture.storage.retrieve(key: fixture.storageKey), original)
            } else {
                XCTAssertEqual(viewModel.state, .failed(.sessionMissing))
                XCTAssertNil(try fixture.storage.retrieve(key: fixture.storageKey), "Fallback must purge the current session")
                let reopened = SupabaseClientProvider(config: fixture.config, authStorage: fixture.storage, session: fixture.session,
                    autoRefreshToken: false, authRegistry: SupabaseAuthClientRegistry(invalidationDirectory: directory))
                XCTAssertNil(reopened.client.auth.currentSession, "Verified fallback must deny cold restore without a marker")
            }
        }
    }

    func testCanonicalRevocationReportsStorageUnavailableWhenNeitherDenialCanBeWritten() async throws {
        let directories = try AuthInvalidationTestDirectories(primaryWritable: false, fallbackWritable: false)
        addTeardownBlock { directories.remove() }
        XCTAssertThrowsError(try Data().write(to: directories.primary.appendingPathComponent("write-check"), options: .atomic))
        XCTAssertThrowsError(try FileManager.default.createDirectory(at: directories.fallback.appendingPathComponent("write-check"),
            withIntermediateDirectories: true))
        let fixture = try AuthLifecycleFixture(expiredOriginal: true,
            invalidationDirectory: directories.primary, fallbackInvalidationDirectory: directories.fallback)
        let provider = fixture.provider
        let service = SupabaseAuthService(provider: provider)
        let generation = service.authGeneration
        let viewModel = SupabaseAuthViewModel(authService: service)
        let storageUnavailable = expectation(description: "A swallowed SDK deletion error reaches the lifecycle")
        let error = SupabaseAuthServiceError.unknown(message: "Local session removal failed")
        let observation = viewModel.$state.filter { $0 == .failed(error) }.prefix(1).sink { _ in storageUnavailable.fulfill() }
        defer { observation.cancel() }
        let transport = SupabaseTransportClient(clientProvider: provider)
        let refresh = Task { () -> (any Error)? in
            do { _ = try await transport.authenticatedUserID(); return nil }
            catch { return error }
        }
        defer { fixture.transport.releaseRefresh(); refresh.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let retained = try XCTUnwrap(fixture.storage.retrieve(key: fixture.storageKey))
        fixture.storage.failRemoval(key: fixture.storageKey)
        guard fixture.transport.rejectRefreshAsRevoked() else {
            return XCTFail("The single fixture SDK refresh must reach the versioned denial barrier")
        }
        let rejection = await refresh.value
        guard case .sessionMissing? = rejection as? SupabaseTransportClientError else {
            return XCTFail("The SDK's canonical denial still maps to sessionMissing")
        }
        await fulfillment(of: [storageUnavailable], timeout: 3)
        XCTAssertFalse(service.acceptsAuthGeneration(generation))
        XCTAssertNil(service.currentSession)
        XCTAssertNil(viewModel.localMutationOwnerUserID)
        XCTAssertEqual(viewModel.state, .failed(error))
        XCTAssertEqual(fixture.transport.refreshRequestCount, 1)
        XCTAssertEqual(try fixture.storage.retrieve(key: fixture.storageKey), retained)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directories.primary.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directories.fallback.path).isEmpty)
    }

    func testBoundedRpcRefresh500KeepsStructuredTransientFailureBeforeRpc() async throws {
        let fixture = try AuthLifecycleFixture(refreshStatus: 500, expiredOriginal: true)
        let remote = SupabaseTransportClient(clientProvider: fixture.provider)
        let request = Task { () -> AutomaticSyncFailure? in
            do { _ = try await remote.boundedRPC("auth_probe_never_dispatched", parameters: ["probe": "synthetic"], maximumResponseBytes: 1024); return nil }
            catch { return AutomaticSyncFailure.classify(error) }
        }
        defer { request.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        let observedFailure = await request.value
        let failure = try XCTUnwrap(observedFailure)
        XCTAssertEqual(failure.disposition, .transient)
        XCTAssertEqual(failure.category, .server)
        XCTAssertEqual(failure.httpStatus, 500)
        XCTAssertEqual(fixture.transport.requestCount, fixture.transport.refreshRequestCount,
            "Raw URLProtocol ingress must contain auth refresh requests only; business RPC is not admitted")
    }

    func testTransportRefreshNetworkFailureDoesNotBecomeMissingSession() async throws {
        let fixture = try AuthLifecycleFixture(expiredOriginal: true, refreshFailureCode: .notConnectedToInternet)
        let remote = SupabaseTransportClient(clientProvider: fixture.provider)
        let request = Task { () -> AutomaticSyncFailure? in
            do { _ = try await remote.authenticatedUserID(); return nil }
            catch { return AutomaticSyncFailure.classify(error) }
        }
        defer { request.cancel() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        let observedFailure = await request.value
        let failure = try XCTUnwrap(observedFailure)
        XCTAssertEqual(failure.disposition, .transient)
        XCTAssertEqual(failure.category, .network)
        XCTAssertNil(failure.httpStatus)
        XCTAssertEqual(failure.urlErrorCode, URLError.notConnectedToInternet.rawValue)
        XCTAssertEqual(SupabaseAuthService(provider: fixture.provider).currentSession?.userID, fixture.original.user.id)
    }

    func testR23ConfirmedSessionAbsenceThenUnavailableReadCannotReviveTheEarlierWitness() async throws {
        let fixture = try AuthLifecycleFixture()
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        let originalWitness = try XCTUnwrap(service.localIdentityReadWitness)
        XCTAssertEqual(viewModel.localMutationOwnerUserID, fixture.original.user.id)
        try fixture.storage.remove(key: fixture.storageKey)
        XCTAssertNil(fixture.provider.client.auth.currentSession)
        fixture.storage.failRetrieval(key: fixture.storageKey)
        defer { fixture.storage.failRetrieval(key: nil) }
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertNil(viewModel.localMutationOwnerUserID)
        XCTAssertFalse(service.acceptsLocalIdentityReadWitness(originalWitness))
        XCTAssertFalse(viewModel.isSignedIn)
        XCTAssertEqual(fixture.transport.requestCount, 0)
    }

    func testR23ChangedSDKSessionBodyCannotReuseTheEarlierOwnerWitness() async throws {
        let fixture = try AuthLifecycleFixture()
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        let originalWitness = try XCTUnwrap(service.localIdentityReadWitness)
        var publications = 0
        let observation = viewModel.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        let unchanged = try XCTUnwrap(viewModel.sessionInfo)
        for _ in 0..<3 { viewModel.refreshCurrentSessionSnapshot() }
        viewModel.apply(.init(generation: service.authGeneration, event: .initialSession(unchanged)))
        viewModel.apply(.init(generation: service.authGeneration, event: .tokenRefreshed(unchanged)))
        XCTAssertEqual(publications, 0, "An identical accepted SDK body/witness must not invalidate the business root")
        XCTAssertEqual(service.localIdentityReadWitness, originalWitness)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try fixture.storage.store(key: fixture.storageKey, value: encoder.encode(fixture.original))
        XCTAssertEqual(service.currentSession, unchanged, "Exercise a new read epoch with identical displayed fields")
        XCTAssertNotEqual(service.localIdentityReadWitness, originalWitness)
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertGreaterThan(publications, 0, "Identical displayed fields must not suppress a changed SDK witness")
        XCTAssertEqual(viewModel.localMutationOwnerUserID, fixture.original.user.id)
        let acceptedWitnessBeforeNewOwner = try XCTUnwrap(service.localIdentityReadWitness)
        publications = 0
        try fixture.storage.store(key: fixture.storageKey, value: JSONEncoder().encode(fixture.newLogin))
        XCTAssertEqual(fixture.provider.client.auth.currentSession?.user.id, fixture.newLogin.user.id)
        XCTAssertFalse(service.acceptsLocalIdentityReadWitness(acceptedWitnessBeforeNewOwner))
        XCTAssertNil(viewModel.localMutationOwnerUserID, "A successful read of another owner invalidates the old value immediately")
        fixture.storage.failRetrieval(key: fixture.storageKey)
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertNil(viewModel.localMutationOwnerUserID, "A later storage fault cannot resurrect the first owner's witness")
        XCTAssertGreaterThan(publications, 0, "A changed/absent SDK body must still publish and withdraw the prior presentation")
        fixture.storage.failRetrieval(key: nil)
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertEqual(viewModel.localMutationOwnerUserID, fixture.newLogin.user.id)
        XCTAssertNotEqual(service.localIdentityReadWitness, originalWitness)
    }

    func testR23LateActualRefresh401CannotRevokeANewerInteractiveGeneration() async throws {
        let fixture = try AuthLifecycleFixture(refreshStatus: 401, expiredOriginal: true)
        let oldGeneration = fixture.provider.authSnapshot.generation
        let oldClient = fixture.provider.client
        let late = Task { () -> (any Error)? in
            do { _ = try await oldClient.auth.refreshSession(); return nil }
            catch { return error }
        }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let newLogin = try await fixture.makeNativeSignInService().signInWithGoogle()
        XCTAssertNotEqual(newLogin.generation, oldGeneration)
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        fixture.transport.releaseRefresh()
        let lateError = await late.value
        let error = try XCTUnwrap(lateError)
        guard let authError = error as? AuthError, case let .api(_, _, _, response) = authError else {
            return XCTFail("The controlled late response must be an actual SDK API error")
        }
        XCTAssertEqual(response.statusCode, 401)
        fixture.provider.recordSessionReadFailure(error, generation: oldGeneration)
        XCTAssertTrue(fixture.provider.acceptsAuthGeneration(newLogin.generation))
        XCTAssertFalse(fixture.provider.requiresReauthentication(generation: newLogin.generation))
        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(viewModel.localMutationOwnerUserID, fixture.newLogin.user.id)
    }

    func testR23ExpiredSDKBootstrapHeldRefreshRetainsQualifiedLocalWriterBeforeCloudSessionIsReady() async throws {
        let local = try await makeR23QualifiedAuthLocalFixture(expiredOriginal: true)
        await fulfillment(of: [local.auth.transport.refreshStarted], timeout: 3)
        defer { local.auth.transport.releaseRefresh() }
        XCTAssertTrue(try XCTUnwrap(local.service.currentSession).isExpired)
        XCTAssertFalse(local.viewModel.requiresSignInForPresentation)
        XCTAssertTrue(local.viewModel.isRestoringSessionForPresentation || local.viewModel.isSessionTemporarilyUnavailableForPresentation)
        XCTAssertFalse(local.viewModel.isSignedIn)
        XCTAssertEqual(local.viewModel.localMutationOwnerUserID, local.auth.original.user.id)
        XCTAssertTrue(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults))
        try Task126OwnerStoreGate.withLocalMutationFence(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults) { context in
            let barcode = local.barcode
            let product = try XCTUnwrap(context.fetch(FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == barcode })).first)
            let baseline = LocalPendingChangeLogicalKey.productFingerprintHash(product)
            product.productName = "Saved before held refresh completes"
            try LocalPendingChangeAccumulator(context: context, ownerUserID: local.viewModel.localMutationOwnerUserID,
                storeIdentity: try XCTUnwrap(local.controller.activeManifest?.storeIdentity))
                .recordProductChange(product: product, operation: .update, origin: .manualCatalogSave,
                    changedFields: ["productName"], baselineFingerprintHash: baseline)
            try context.save()
        }
        let read = ModelContext(local.controller.modelContainer)
        let barcode = local.barcode
        let product = try XCTUnwrap(read.fetch(FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == barcode })).first)
        XCTAssertEqual(product.productName, "Saved before held refresh completes")
        let pending = try XCTUnwrap(read.fetch(FetchDescriptor<LocalPendingChange>()).first)
        XCTAssertEqual(pending.intendedFingerprintHash, LocalPendingChangeLogicalKey.productFingerprintHash(product))
        XCTAssertNil(pending.lastAttemptAt)
        XCTAssertEqual(local.auth.transport.refreshRequestCount, 1)
        XCTAssertTrue(local.auth.transport.logoutScopes.isEmpty)
        XCTAssertFalse(local.viewModel.isSignedIn, "The guarded Save must finish while the SDK refresh response remains held")
    }

    func testR23TransientSDKSessionReadFailureKeepsQualifiedLocalReadEditSaveAndLogoutRevokesIt() async throws {
        let local = try await makeR23QualifiedAuthLocalFixture()
        let generation = local.service.authGeneration
        let known = try XCTUnwrap(local.viewModel.sessionInfo)
        let stored = try XCTUnwrap(local.auth.storage.retrieve(key: local.auth.storageKey))
        XCTAssertTrue(local.viewModel.isSignedIn)
        XCTAssertTrue(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults))
        local.auth.storage.failRetrieval(key: local.auth.storageKey)
        defer { local.auth.storage.failRetrieval(key: nil) }
        XCTAssertNil(local.auth.provider.client.auth.currentSession,
            "The actual SDK must reach its nil-session branch after the injected transient storage read error")
        local.viewModel.refreshCurrentSessionSnapshot()
        XCTAssertNil(local.viewModel.sessionInfo)
        XCTAssertFalse(local.viewModel.isSignedIn, "A local identity must not manufacture cloud authentication")
        XCTAssertFalse(local.viewModel.requiresSignInForPresentation,
            "A transient same-generation SDK nil must not advertise Accedi")
        XCTAssertTrue(local.viewModel.isSessionTemporarilyUnavailableForPresentation)
        XCTAssertEqual(local.service.authGeneration, generation)
        XCTAssertTrue(local.service.acceptsAuthGeneration(generation))
        XCTAssertTrue(Task126OwnerStoreGate.hasCurrentLocalBodyProof(local.controller.modelContainer))
        XCTAssertTrue(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults),
            "A transient SDK read failure must retain only the already qualified local capability")
        // This is the actual production writer gate, using the value exposed to
        // Database/EditProductView. The caller never substitutes a known owner.
        let savedID = try Task126OwnerStoreGate.withLocalMutationFence(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults) { context in
            let barcode = local.barcode
            let product = try XCTUnwrap(context.fetch(FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == barcode })).first)
            XCTAssertEqual(product.productName, "Known qualified local product")
            let baseline = LocalPendingChangeLogicalKey.productFingerprintHash(product)
            product.productName = "Saved while SDK session read is unavailable"
            let saved = try XCTUnwrap(LocalPendingChangeAccumulator(context: context,
                ownerUserID: local.viewModel.localMutationOwnerUserID,
                storeIdentity: try XCTUnwrap(local.controller.activeManifest?.storeIdentity))
                .recordProductChange(product: product, operation: .update, origin: .manualCatalogSave,
                    changedFields: ["productName"], baselineFingerprintHash: baseline))
            try context.save()
            return saved.changeID
        }
        let read = ModelContext(local.controller.modelContainer)
        let barcode = local.barcode
        let savedProduct = try XCTUnwrap(read.fetch(FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == barcode })).first)
        XCTAssertEqual(savedProduct.productName, "Saved while SDK session read is unavailable")
        let savedIntent = LocalPendingChangeCASToken(try XCTUnwrap(read.fetch(FetchDescriptor<LocalPendingChange>()).first {
            $0.changeID == savedID
        }))
        XCTAssertEqual(savedIntent.intendedFingerprintHash, LocalPendingChangeLogicalKey.productFingerprintHash(savedProduct))
        XCTAssertNil(savedIntent.lastAttemptAt)
        XCTAssertEqual(local.auth.transport.requestCount, 0, "Read/edit/Save must finish without any auth HTTP")
        local.auth.storage.failRetrieval(key: nil)
        XCTAssertEqual(try local.auth.storage.retrieve(key: local.auth.storageKey), stored,
            "The injected read fault never deleted or replaced the persisted SDK session")
        try await local.service.signOut()
        XCTAssertNil(local.viewModel.localMutationOwnerUserID,
            "The auth generation fence must revoke cached identity immediately, before a delayed view-model event")
        local.viewModel.refreshCurrentSessionSnapshot()
        local.viewModel.apply(.init(generation: generation, event: .tokenRefreshed(known)))
        XCTAssertNil(local.viewModel.localMutationOwnerUserID, "An earlier callback cannot restore the retired local identity")
        XCTAssertFalse(local.viewModel.isSignedIn)
        XCTAssertFalse(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults))
        XCTAssertThrowsError(try Task126OwnerStoreGate.withLocalMutationFence(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults) { _ in
                XCTFail("The business writer must not run after logout")
            })
        let afterLogout = ModelContext(local.controller.modelContainer)
        XCTAssertTrue(savedIntent.matches(try XCTUnwrap(afterLogout.fetch(FetchDescriptor<LocalPendingChange>()).first {
            $0.changeID == savedID
        })))
        XCTAssertEqual(try afterLogout.fetch(FetchDescriptor<Product>(predicate: #Predicate { $0.barcode == barcode })).first?.productName,
            "Saved while SDK session read is unavailable")
    }

    func testR23AuthoritativelyAbsentSDKSessionCannotReuseEarlierLocalIdentityInTheSameGeneration() async throws {
        let local = try await makeR23QualifiedAuthLocalFixture()
        let generation = local.service.authGeneration
        XCTAssertNotNil(local.viewModel.localMutationOwnerUserID)
        let before = ModelContext(local.controller.modelContainer)
        let pending = LocalPendingChangeCASToken(try XCTUnwrap(before.fetch(FetchDescriptor<LocalPendingChange>()).first))
        // First make the public snapshot nil through a genuine transient read
        // failure. Definitive absence must still notify with those same values.
        local.auth.storage.failRetrieval(key: local.auth.storageKey)
        local.viewModel.refreshCurrentSessionSnapshot()
        XCTAssertNil(local.viewModel.sessionInfo)
        XCTAssertNotNil(local.viewModel.localMutationOwnerUserID)
        local.auth.storage.failRetrieval(key: nil)
        var publications = 0
        let observation = local.viewModel.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        try local.auth.storage.remove(key: local.auth.storageKey)
        XCTAssertNil(try local.auth.storage.retrieve(key: local.auth.storageKey),
            "This is a completed absence read, not a transient storage error")
        XCTAssertNil(local.auth.provider.client.auth.currentSession)
        local.viewModel.refreshCurrentSessionSnapshot()
        XCTAssertGreaterThan(publications, 0, "A confirmed absence cannot be suppressed because the UI was already nil")
        XCTAssertEqual(local.service.authGeneration, generation)
        XCTAssertNil(local.viewModel.localMutationOwnerUserID,
            "A same-generation RAM value cannot override definitive disappearance of the current SDK session")
        XCTAssertFalse(local.viewModel.isSignedIn)
        XCTAssertFalse(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults))
        XCTAssertThrowsError(try Task126OwnerStoreGate.withLocalMutationFence(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults) { _ in
                XCTFail("The business writer must not run after confirmed SDK session absence")
            })
        XCTAssertTrue(pending.matches(try XCTUnwrap(ModelContext(local.controller.modelContainer)
            .fetch(FetchDescriptor<LocalPendingChange>()).first)))
        XCTAssertEqual(local.auth.transport.requestCount, 0)
    }

    func testR23CachedLocalIdentityCannotBypassConfirmedRevocationOrAppearWithoutAcceptedSDKIdentity() async throws {
        let local = try await makeR23QualifiedAuthLocalFixture()
        local.auth.storage.failRetrieval(key: local.auth.storageKey)
        defer { local.auth.storage.failRetrieval(key: nil) }
        XCTAssertNil(local.auth.provider.client.auth.currentSession)
        local.viewModel.refreshCurrentSessionSnapshot()
        let localOwner = try XCTUnwrap(local.viewModel.localMutationOwnerUserID,
            "This negative must begin from the positively admitted same-generation local identity")
        XCTAssertTrue(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: localOwner, defaults: local.defaults))
        let manifest = try XCTUnwrap(local.controller.activeManifest)
        let before = ModelContext(local.controller.modelContainer)
        let token = LocalPendingChangeCASToken(try XCTUnwrap(before.fetch(FetchDescriptor<LocalPendingChange>()).first))
        // Traverse the real AppStorage leaf used by App/ContentView, not a mock
        // authority publisher. Unrelated defaults must not publish the same UI value.
        let revisionState = LocalAuthorizationRevisionState(defaults: local.defaults)
        let initialRevision = revisionState.revision
        let mounted = expectation(description: "Revision observation mounted")
        let changed = expectation(description: "Actual device denial reaches root UI revision")
        var publications: [Int] = []
        let observation = revisionState.$revision.dropFirst().sink { value in
            publications.append(value)
            if value == initialRevision + 1 { changed.fulfill() }
        }
        defer { observation.cancel() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: LocalAuthorizationRevisionObservation(state: revisionState)
            .defaultAppStorage(local.defaults).onAppear { mounted.fulfill() })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [mounted], timeout: 5)
        local.defaults.set("unrelated", forKey: "task146.revision-observer.unrelated")
        XCTAssertEqual(revisionState.revision, initialRevision)
        XCTAssertTrue(publications.isEmpty)
        let denial = ShopDeviceAuthorizationSnapshot(status: "revoked", code: "R23_CONFIRMED_DENIAL", canWrite: false,
            serverTime: nil, lastSeenAt: nil, reasonCode: "revoked", recommendedAction: "contact_admin", checkedAt: Date())
        XCTAssertTrue(SelectedShopStore(defaults: local.defaults).recordDeviceAuthorization(denial,
            ownerUserID: localOwner, shopID: manifest.shopID, deviceIdentityHash: manifest.deviceIdentityHash))
        XCTAssertFalse(Task126OwnerStoreGate.permitsSameScopeLocalAccess(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults))
        XCTAssertThrowsError(try Task126OwnerStoreGate.withLocalMutationFence(modelContainer: local.controller.modelContainer,
            ownerUserID: local.viewModel.localMutationOwnerUserID, defaults: local.defaults) { _ in
                XCTFail("A value-only cached owner must never bypass the current device denial")
            })
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertEqual(revisionState.revision, initialRevision + 1)
        XCTAssertEqual(publications, [initialRevision + 1],
                       "Initial or unrelated defaults notifications must not republish the same revision")
        let read = ModelContext(local.controller.modelContainer)
        XCTAssertTrue(token.matches(try XCTUnwrap(read.fetch(FetchDescriptor<LocalPendingChange>()).first)))
        let cold = SupabaseAuthViewModel(authService: SupabaseAuthService(provider: local.auth.provider))
        XCTAssertNil(cold.sessionInfo)
        XCTAssertNil(cold.localMutationOwnerUserID,
            "A new view model with no accepted SDK identity cannot reconstruct an owner from a binding hash")
        XCTAssertFalse(cold.isSignedIn)
        XCTAssertEqual(local.auth.transport.requestCount, 0)
    }

    private func makeR23QualifiedAuthLocalFixture(expiredOriginal: Bool = false) async throws -> (
        defaults: UserDefaults, controller: SyncStoreGenerationController, auth: AuthLifecycleFixture,
        service: SupabaseAuthService, viewModel: SupabaseAuthViewModel, barcode: String
    ) {
        let local = try await makeQualifiedSyncStateFixture(includesAuth: true)
        let owner = try XCTUnwrap(local.authViewModel?.localMutationOwnerUserID)
        let auth = try AuthLifecycleFixture(expiredOriginal: expiredOriginal, originalUserID: owner)
        let service = SupabaseAuthService(provider: auth.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        XCTAssertEqual(viewModel.localMutationOwnerUserID, owner)
        let barcode = "R23_AUTH_LOCAL_\(UUID().uuidString.lowercased())"
        try Task126OwnerStoreGate.withLocalMutationFence(modelContainer: local.controller.modelContainer,
            ownerUserID: viewModel.localMutationOwnerUserID, defaults: local.defaults) { context in
            let product = Product(barcode: barcode, productName: "Known qualified local product")
            context.insert(product)
            try LocalPendingChangeAccumulator(context: context, ownerUserID: owner,
                storeIdentity: try XCTUnwrap(local.controller.activeManifest?.storeIdentity))
                .recordProductChange(product: product, operation: .create, origin: .manualCatalogSave,
                    changedFields: ["barcode", "productName"])
            try context.save()
        }
        XCTAssertNotNil(local.controller.activeManifest)
        XCTAssertTrue(Task126OwnerStoreGate.hasCurrentLocalBodyProof(local.controller.modelContainer))
        return (local.defaults, local.controller, auth, service, viewModel, barcode)
    }

    func testExpiredKnownSessionKeepsLocalMutationIdentityWhileRefreshIsHeldAndLogoutClearsIt() async throws {
        let fixture = try AuthLifecycleFixture(expiredOriginal: true)
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        defer { fixture.transport.releaseRefresh() }
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        XCTAssertEqual(viewModel.sessionInfo?.userID, fixture.original.user.id)
        XCTAssertFalse(viewModel.isSignedIn, "Cloud calls still require the existing valid session gate")
        XCTAssertFalse(viewModel.requiresSignInForPresentation)
        XCTAssertTrue(viewModel.isRestoringSessionForPresentation || viewModel.isSessionTemporarilyUnavailableForPresentation)
        XCTAssertEqual(viewModel.localMutationOwnerUserID, fixture.original.user.id,
            "Known SDK identity must reach the exact local store fence before refresh completes")
        fixture.transport.releaseRefresh()
        _ = try await fixture.provider.client.auth.session
        try await service.signOut()
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertNil(viewModel.localMutationOwnerUserID, "Explicit logout must remove local identity")
        viewModel.apply(.init(generation: service.authGeneration, event: .signedOut))
        XCTAssertTrue(viewModel.requiresSignInForPresentation)
    }

    func testEarlierRefreshCannotRestoreCompletedLogoutOrRestart() async throws {
        let fixture = try AuthLifecycleFixture()
        let service = SupabaseAuthService(provider: fixture.provider)
        let oldClient = fixture.provider.client
        let registration = await oldClient.auth.onAuthStateChange { event, _ in
            if event == .tokenRefreshed { XCTFail("The retired SDK published a token refresh") }
        }
        defer { registration.remove() }
        let refresh = Task { try await oldClient.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        try await service.signOut()
        XCTAssertNil(service.currentSession)
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertNil(service.currentSession, "Late refresh must not restore the completed logout")
        let restarted = fixture.makeIndependentSDKClient()
        XCTAssertNil(restarted.auth.currentSession, "Restart on the same persisted storage must remain signed out")
    }

    private func assertRetiredRefreshDiscarded(
        _ refresh: Task<Session, any Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        do {
            _ = try await refresh.value
            XCTFail("The SDK accepted a refresh after its session was retired", file: file, line: line)
        } catch AuthError.refreshDiscarded {}
    }

    func testBackgroundProviderRefreshCannotRestoreForegroundLogout() async throws {
        let fixture = try AuthLifecycleFixture()
        let backgroundProvider = fixture.makeProvider()
        let oldBackgroundClient = backgroundProvider.client
        let refresh = Task { try await oldBackgroundClient.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        try await SupabaseAuthService(provider: fixture.provider).signOut()
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertNil(fixture.provider.client.auth.currentSession)
        XCTAssertNil(backgroundProvider.client.auth.currentSession)
        XCTAssertNil(fixture.makeIndependentSDKClient().auth.currentSession)
    }

    func testEarlierRefreshCannotOverwriteDifferentAccountLogin() async throws {
        try await assertEarlierRefreshCannotOverwriteNewLogin(sameUser: false)
    }

    func testEarlierRefreshCannotOverwriteSameAccountNewLogin() async throws {
        try await assertEarlierRefreshCannotOverwriteNewLogin(sameUser: true)
    }

    private func assertEarlierRefreshCannotOverwriteNewLogin(sameUser: Bool) async throws {
        let fixture = try AuthLifecycleFixture(sameUserForNewLogin: sameUser)
        let oldClient = fixture.provider.client
        let refresh = Task { try await oldClient.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        try await SupabaseAuthService(provider: fixture.provider).signOut()
        let newSession = try await fixture.provider.client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-new-login"))
        XCTAssertEqual(newSession.user.id, fixture.newLogin.user.id)
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertEqual(fixture.provider.client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
    }

    func testOrdinaryRefreshAndBootstrapRemainValid() async throws {
        let fixture = try AuthLifecycleFixture()
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        XCTAssertTrue(viewModel.isSignedIn)
        let refresh = Task { try await fixture.provider.client.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        _ = try await refresh.value
        XCTAssertEqual(fixture.provider.client.auth.currentSession?.accessToken, fixture.refreshed.accessToken)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.refreshed.accessToken)
    }

    func testForegroundAndBackgroundUseOneClientPerProjectStorageKey() async throws {
        let fixture = try AuthLifecycleFixture()
        XCTAssertTrue(fixture.provider.client === fixture.makeProvider().client)
        let other = SupabaseClientProvider(config: .init(projectURL: URL(string: "https://other-project.example.invalid")!,
            publishableKey: "synthetic-other-publishable", productImageAPIBaseURL: nil),
            authStorage: fixture.storage, session: fixture.session, autoRefreshToken: false,
            authRegistry: fixture.registry)
        XCTAssertFalse(fixture.provider.client === other.client)
        XCTAssertNil(other.client.auth.currentSession)
    }

    func testBufferedSDKEventCannotReviveLogoutOrReplaceSameUserNewLogin() async throws {
        let fixture = try AuthLifecycleFixture(sameUserForNewLogin: true)
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        var events = service.authStateChanges().makeAsyncIterator()
        let nextEvent = await events.next()
        let buffered = try XCTUnwrap(nextEvent)
        try await service.signOut()
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertFalse(viewModel.isSignedIn)
        viewModel.apply(buffered)
        XCTAssertFalse(viewModel.isSignedIn, "An already buffered SDK event keeps its retired generation")
        _ = try await fixture.provider.client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-new-login"))
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertEqual(viewModel.sessionInfo?.email, fixture.newLogin.user.email)
        viewModel.apply(buffered)
        XCTAssertEqual(viewModel.sessionInfo?.email, fixture.newLogin.user.email)
        XCTAssertEqual(viewModel.sessionInfo?.userID, fixture.newLogin.user.id)
    }

    func testInteractiveGenerationDoesNotBootstrapRetiredExpiredSession() async throws {
        let fixture = try AuthLifecycleFixture(expiredOriginal: true)
        let oldClient = fixture.provider.client
        let oldBootstrap = Task { try await oldClient.auth.session }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let oldRegistration = await oldClient.auth.onAuthStateChange { event, _ in
            if event == .tokenRefreshed { XCTFail("The retired bootstrap published a token refresh") }
        }
        defer {
            oldRegistration.remove()
            fixture.transport.releaseRefresh()
            oldBootstrap.cancel()
        }
        let replacement = try await fixture.provider.prepareInteractiveSignIn()
        let retainedExpiredSession = replacement.client.auth.currentSession
        XCTAssertNil(retainedExpiredSession, "Explicit login must start from verified empty session storage")
        var bootstrap: Task<Session?, Never>?
        if retainedExpiredSession != nil {
            // Before the fix this is the *new generation's* SDK bootstrap A.
            // Its valid reply must not overwrite B completed on the same client.
            bootstrap = Task { try? await replacement.client.auth.session }
            await fulfillment(of: [fixture.transport.secondRefreshStarted], timeout: 3)
        }
        _ = try await replacement.client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-new-login"))
        fixture.transport.releaseRefresh(index: 1)
        _ = await bootstrap?.value
        fixture.transport.releaseRefresh(index: 0)
        try await assertRetiredRefreshDiscarded(oldBootstrap)
        XCTAssertEqual(fixture.provider.client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(fixture.transport.refreshRequestCount, 1, "Only the retired ordinary bootstrap was allowed to start")
    }

    func testOrdinaryExpiredBootstrapRefreshRemainsValid() async throws {
        let fixture = try AuthLifecycleFixture(expiredOriginal: true)
        let service = SupabaseAuthService(provider: fixture.provider)
        let viewModel = SupabaseAuthViewModel(authService: service)
        XCTAssertFalse(viewModel.isSignedIn)
        var events = service.authStateChanges().makeAsyncIterator()
        _ = await events.next()
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        let nextRefresh = await awaitNextTokenRefresh(&events)
        let refreshed = try XCTUnwrap(nextRefresh)
        viewModel.apply(refreshed)
        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(service.currentSession?.email, fixture.refreshed.user.email)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.refreshed.accessToken)
    }

    private func awaitNextTokenRefresh(_ events: inout AsyncStream<SupabaseScopedAuthEvent>.Iterator) async -> SupabaseScopedAuthEvent? {
        while let event = await events.next() {
            if case .tokenRefreshed = event.event { return event }
        }
        return nil
    }

    func testNewExplicitLoginRetiresEarlierRefreshEvenWithoutLogout() async throws {
        let fixture = try AuthLifecycleFixture()
        let oldClient = fixture.provider.client
        let refresh = Task { try await oldClient.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let service = fixture.makeNativeSignInService()
        let login = try await service.signInWithGoogle()
        XCTAssertEqual(login.info.userID, fixture.newLogin.user.id)
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertEqual(fixture.provider.client.auth.currentSession?.accessToken, fixture.newLogin.accessToken)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
    }

    func testEarlierSDKSignInCompletionCannotReturnSuccessAfterLogoutAndNewLogin() async throws {
        let fixture = try AuthLifecycleFixture(holdFirstLogin: true)
        let service = fixture.makeNativeSignInService()
        let login = Task { try await service.signInWithGoogle() }
        await fulfillment(of: [fixture.transport.loginStarted], timeout: 3)
        try await service.signOut()
        let current = try await service.signInWithGoogle()
        fixture.transport.releaseLogin()
        do { _ = try await login.value; XCTFail("Retired sign-in completion must be rejected") }
        catch let failure as SupabaseAuthOperationFailure {
            XCTAssertNotEqual(failure.generation, current.generation)
            XCTAssertEqual(failure.error, .oauthCancelled)
        }
        XCTAssertEqual(service.currentSession?.email, fixture.newLogin.user.email)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
    }

    func testViewModelDropsEarlierSignInSuccessAfterNewLogin() async throws {
        try await assertViewModelDropsEarlierSignIn(heldStatus: 200)
    }

    func testViewModelDropsEarlierSignInFailureAfterNewLogin() async throws {
        try await assertViewModelDropsEarlierSignIn(heldStatus: 500)
    }

    private func assertViewModelDropsEarlierSignIn(heldStatus: Int) async throws {
        let fixture = try AuthLifecycleFixture(holdFirstLogin: true, heldLoginStatus: heldStatus)
        let oldCompletion = expectation(description: "Old real SDK sign-in result returned")
        var signInCalls = 0
        let service = SupabaseAuthService(provider: fixture.provider, googleSignIn: { client, _ in
            signInCalls += 1
            let isOld = signInCalls == 1
            defer { if isOld { oldCompletion.fulfill() } }
            return try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-native-login"))
        })
        try await service.signOut()
        let viewModel = SupabaseAuthViewModel(authService: service)
        viewModel.signInWithGoogle()
        await fulfillment(of: [fixture.transport.loginStarted], timeout: 3)
        try await service.signOut()
        _ = try await service.signInWithGoogle()
        viewModel.refreshCurrentSessionSnapshot()
        XCTAssertEqual(viewModel.sessionInfo?.email, fixture.newLogin.user.email)
        let staleState = expectation(description: "Retired result must not publish a new VM state")
        staleState.isInverted = true
        let observation = viewModel.$state.dropFirst().sink { state in
            if state != .signedIn { staleState.fulfill() }
        }
        defer { observation.cancel() }
        fixture.transport.releaseLogin()
        await fulfillment(of: [oldCompletion], timeout: 3)
        // Inverted publication observation also lets the queued MainActor
        // consumer execute; the HTTP race itself is controlled by the transport.
        await fulfillment(of: [staleState], timeout: 0.2)
        XCTAssertTrue(viewModel.isSignedIn)
        XCTAssertEqual(viewModel.sessionInfo?.email, fixture.newLogin.user.email)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
    }

    func testLogoutHTTPFailureStillRetiresRefreshAndClearsPersistedSession() async throws {
        let fixture = try AuthLifecycleFixture(logoutStatus: 500)
        let oldClient = fixture.provider.client
        let refresh = Task { try await oldClient.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let service = SupabaseAuthService(provider: fixture.provider)
        do { try await service.signOut(); XCTFail("Remote logout failure must be reported") }
        catch let failure as SupabaseAuthOperationFailure {
            XCTAssertEqual(failure.generation, service.authGeneration)
            XCTAssertNotEqual(failure.error, .oauthCancelled)
        }
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertNil(service.currentSession)
        XCTAssertNil(fixture.makeIndependentSDKClient().auth.currentSession)
        XCTAssertFalse(fixture.transport.logoutScopes.isEmpty)
        XCTAssertTrue(fixture.transport.logoutScopes.allSatisfy { $0 == "local" },
            "SDK HTTP retries must retain the local sign-out scope")
    }

    func testLogoutIntentDeniesColdRestoreBeforeSDKReadsOrDeletes() async throws {
        for primaryWritable in [true, false] {
            let directories = try AuthInvalidationTestDirectories(primaryWritable: primaryWritable)
            addTeardownBlock { directories.remove() }
            let fixture = try AuthLifecycleFixture()
            let makeProvider = {
                SupabaseClientProvider(config: fixture.config, authStorage: fixture.storage, session: fixture.session,
                    autoRefreshToken: false, authRegistry: directories.makeRegistry())
            }
            let provider = makeProvider()
            XCTAssertEqual(makeProvider().client.auth.currentSession?.user.id, fixture.original.user.id,
                "Offline restoration works before a logout intent exists")
            let original = try XCTUnwrap(fixture.storage.retrieve(key: fixture.storageKey))
            let retiring = try provider.beginSignOut()
            XCTAssertEqual(fixture.transport.requestCount, 0)
            XCTAssertFalse(provider.acceptsAuthGeneration(retiring.generation))
            XCTAssertEqual(try fixture.storage.retrieve(key: fixture.storageKey), original)
            XCTAssertNil(makeProvider().client.auth.currentSession,
                "The state visible to a new process denies restore even before SDK deletion or network")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directories.fallback.path).count,
                primaryWritable ? 0 : 1)

            let other = try AuthLifecycleFixture()
            let otherProvider = SupabaseClientProvider(config: other.config, authStorage: other.storage, session: other.session,
                autoRefreshToken: false, authRegistry: directories.makeRegistry())
            XCTAssertEqual(otherProvider.client.auth.currentSession?.user.id, other.original.user.id)

            try await retiring.client.auth.signOut(scope: SupabaseAuthService.mobileSignOutScope)
            _ = try await provider.finishSignOut(retiring)
            XCTAssertEqual(fixture.transport.logoutScopes, ["local"])
            XCTAssertNil(try fixture.storage.retrieve(key: fixture.storageKey))
            XCTAssertNil(makeProvider().client.auth.currentSession)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directories.primary.path).isEmpty)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directories.fallback.path).isEmpty)
        }
    }

    func testLogoutWithoutEitherMarkerVerifiesLocalPurgeBeforeSDKNetwork() async throws {
        for deletionDenied in [false, true] {
            let directories = try AuthInvalidationTestDirectories(primaryWritable: false, fallbackWritable: false)
            addTeardownBlock { directories.remove() }
            let fixture = try AuthLifecycleFixture(invalidationDirectory: directories.primary,
                fallbackInvalidationDirectory: directories.fallback)
            let provider = fixture.provider
            let service = SupabaseAuthService(provider: provider)
            let storage = fixture.storage
            let key = fixture.storageKey
            let stored = try XCTUnwrap(storage.retrieve(key: key))
            let retiringSDK = provider.client
            if deletionDenied { storage.failRemoval(key: key) }
            let bearer = "Bearer \(fixture.original.accessToken)"
            fixture.transport.observeLogout { request in
                do {
                    let value = try storage.retrieve(key: key)
                    XCTAssertNil(value, "A local SDK logout must see the credential already purged from storage")
                } catch {
                    XCTFail("Could not verify local credential absence before SDK dispatch")
                }
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == bearer,
                    "The SDK keeps the captured local-device authority")
            }
            defer { fixture.transport.observeLogout(nil) }

            if deletionDenied {
                do { try await service.signOut(); XCTFail("Failed persistence cannot start SDK logout or report success") }
                catch is SupabaseAuthOperationFailure { }
                XCTAssertEqual(fixture.transport.requestCount, 0)
                XCTAssertEqual(try storage.retrieve(key: key), stored)
                XCTAssertNotNil(service.reauthenticationFailure(generation: service.authGeneration))
            } else {
                _ = try await service.signOut()
                XCTAssertEqual(fixture.transport.logoutScopes, ["local"])
                XCTAssertNil(try storage.retrieve(key: key))
                let reopened = SupabaseClientProvider(config: fixture.config, authStorage: storage, session: fixture.session,
                    autoRefreshToken: false, authRegistry: directories.makeRegistry())
                XCTAssertNil(reopened.client.auth.currentSession)
            }
            XCTAssertNil(retiringSDK.auth.currentSession)
            XCTAssertNil(service.currentSession)
            XCTAssertNil(service.localIdentityReadWitness)
        }
    }

    func testCancelledLogoutStillRetiresRefreshAndClearsPersistentSession() async throws {
        let fixture = try AuthLifecycleFixture(holdLogout: true)
        let oldClient = fixture.provider.client
        let refresh = Task { try await oldClient.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        let service = SupabaseAuthService(provider: fixture.provider)
        let logout = Task { try await service.signOut() }
        await fulfillment(of: [fixture.transport.logoutStarted], timeout: 3)
        logout.cancel()
        do { _ = try await logout.value; XCTFail("Cancelled logout reports its cancellation") }
        catch is SupabaseAuthOperationFailure { }
        fixture.transport.releaseRefresh()
        try await assertRetiredRefreshDiscarded(refresh)
        XCTAssertNil(service.currentSession)
        XCTAssertNil(fixture.makeIndependentSDKClient().auth.currentSession)
    }

    func testLogoutStorageRemovalFailureCannotClaimSuccessOrPublishOldSession() async throws {
        let fixture = try AuthLifecycleFixture()
        let service = SupabaseAuthService(provider: fixture.provider)
        fixture.storage.failRemoval(key: fixture.storageKey)
        do { try await service.signOut(); XCTFail("SDK-swallowed deletion error must be reported") }
        catch let failure as SupabaseAuthOperationFailure {
            XCTAssertEqual(failure.generation, service.authGeneration)
        }
        XCTAssertNil(service.currentSession, "Failed deletion is blocked in this process")
        XCTAssertFalse(service.acceptsAuthGeneration(service.authGeneration))
        XCTAssertNotNil(fixture.makeIndependentSDKClient().auth.currentSession,
            "Actual deletion failed: this test must not claim a completed restart-safe logout")
        fixture.storage.failRemoval(key: nil)
        _ = try await fixture.makeNativeSignInService().signInWithGoogle()
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
    }

    func testNoOpLegacyRemovalCannotPassEmptySessionVerification() async throws {
        let fixture = try AuthLifecycleFixture()
        try fixture.storage.store(key: "supabase.session", value: JSONEncoder().encode(fixture.original))
        fixture.storage.ignoreRemoval(key: "supabase.session")
        let service = SupabaseAuthService(provider: fixture.provider)
        do { try await service.signOut(); XCTFail("Retained SDK migration alias must fail logout") }
        catch is SupabaseAuthOperationFailure { }
        XCTAssertNil(service.currentSession)
        XCTAssertFalse(service.acceptsAuthGeneration(service.authGeneration))
        XCTAssertNotNil(try fixture.storage.retrieve(key: "supabase.session"))
        fixture.storage.ignoreRemoval(key: nil)
        _ = try await fixture.makeNativeSignInService().signInWithGoogle()
        XCTAssertNil(try fixture.storage.retrieve(key: "supabase.session"))
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.newLogin.accessToken)
    }

    func testRetiredSDKCannotWriteOrRemoveCurrentPKCEVerifier() async throws {
        let fixture = try AuthLifecycleFixture()
        let oldClient = fixture.provider.client
        _ = try oldClient.auth.getOAuthSignInURL(provider: .google)
        XCTAssertNotNil(try fixture.storage.retrieve(key: "\(fixture.storageKey)-code-verifier"))
        try await SupabaseAuthService(provider: fixture.provider).signOut()
        XCTAssertNil(try fixture.storage.retrieve(key: "\(fixture.storageKey)-code-verifier"))
        _ = try fixture.provider.client.auth.getOAuthSignInURL(provider: .google)
        let currentVerifier = try XCTUnwrap(fixture.storage.retrieve(key: "\(fixture.storageKey)-code-verifier"))
        _ = try oldClient.auth.getOAuthSignInURL(provider: .google)
        let requestsBeforeExchange = fixture.transport.requestCount
        do {
            _ = try await oldClient.auth.exchangeCodeForSession(authCode: "synthetic-retired-code")
            XCTFail("The retired SDK exchanged a code without its verifier")
        } catch AuthError.pkceGrantCodeExchange {}
        XCTAssertEqual(fixture.transport.requestCount, requestsBeforeExchange)
        XCTAssertEqual(try fixture.storage.retrieve(key: "\(fixture.storageKey)-code-verifier"), currentVerifier)
    }

    func testFailedSessionStoreCannotPublishSuccessfulLogin() async throws {
        let fixture = try AuthLifecycleFixture()
        try await SupabaseAuthService(provider: fixture.provider).signOut()
        fixture.storage.failStore(key: fixture.storageKey)
        let service = fixture.makeNativeSignInService()
        do { _ = try await service.signInWithGoogle(); XCTFail("SDK store failure is not a persisted login") }
        catch let failure as SupabaseAuthOperationFailure {
            XCTAssertEqual(failure.error, .unknown(message: "Local session persistence failed"))
        }
        XCTAssertNil(service.currentSession)
        XCTAssertNil(fixture.makeIndependentSDKClient().auth.currentSession)
    }

    func testOrdinaryRefreshHTTPFailurePreservesCurrentStoredSession() async throws {
        let fixture = try AuthLifecycleFixture(refreshStatus: 500)
        let service = SupabaseAuthService(provider: fixture.provider)
        let generation = service.authGeneration
        let refresh = Task { try await fixture.provider.client.auth.refreshSession() }
        await fulfillment(of: [fixture.transport.refreshStarted], timeout: 3)
        fixture.transport.releaseRefresh()
        do { _ = try await refresh.value; XCTFail("SDK refresh failure is surfaced") }
        catch { }
        XCTAssertEqual(service.authGeneration, generation)
        XCTAssertEqual(service.currentSession?.email, fixture.original.user.email)
        XCTAssertEqual(fixture.makeIndependentSDKClient().auth.currentSession?.accessToken, fixture.original.accessToken)
    }

}

#if DEBUG && targetEnvironment(simulator)
nonisolated private final class AuthDefaultStoragePublicationObservation: @unchecked Sendable {
    struct Event: Sendable {
        let isMainThread: Bool
        let hasValue: Bool
    }
    private let lock = NSLock()
    private let keys: [String]
    private var previous: [String: Data]
    private var recorded: [String: [Event]] = [:]

    init(keys: [String]) {
        self.keys = keys
        previous = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            UserDefaults.standard.data(forKey: key).map { (key, $0) }
        })
    }
    func recordChanges() {
        let values = keys.map { (key: $0, value: UserDefaults.standard.data(forKey: $0)) }
        let isMainThread = Thread.isMainThread
        lock.withLock {
            for (key, value) in values where previous[key] != value {
                previous[key] = value
                recorded[key, default: []].append(.init(isMainThread: isMainThread, hasValue: value != nil))
            }
        }
        // Never call the provider/fence, mutate defaults or synchronously hop
        // executors from this synchronous notification callback.
    }
    func events(for key: String) -> [Event] { lock.withLock { recorded[key, default: []] } }
}

#endif

nonisolated private struct AuthInvalidationTestDirectories: Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var primary: URL { root.appendingPathComponent("primary", isDirectory: true) }
    var fallback: URL { root.appendingPathComponent("fallback", isDirectory: true) }

    init(primaryWritable: Bool, fallbackWritable: Bool = true) throws {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try files.createDirectory(at: primary, withIntermediateDirectories: false,
                attributes: [.posixPermissions: primaryWritable ? 0o700 : 0o500])
            try files.createDirectory(at: fallback, withIntermediateDirectories: false,
                attributes: [.posixPermissions: fallbackWritable ? 0o700 : 0o500])
        } catch {
            remove()
            throw error
        }
    }

    @MainActor func makeRegistry() -> SupabaseAuthClientRegistry {
        SupabaseAuthClientRegistry(invalidationDirectory: primary, fallbackInvalidationDirectory: fallback)
    }

    func remove() {
        let files = FileManager.default
        for directory in [primary, fallback] {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        try? files.removeItem(at: root)
    }
}

@MainActor
private final class AuthLifecycleFixture {
    let config: SupabaseConfig
    let storage = AuthLifecycleMemoryStorage()
    let registry: SupabaseAuthClientRegistry
    let storageKey: String
    let original: Session
    let transport: AuthLifecycleTransport
    let session: URLSession
    let provider: SupabaseClientProvider
    let refreshed: Session
    let newLogin: Session

    init(sameUserForNewLogin: Bool = false, holdFirstLogin: Bool = false,
         logoutStatus: Int = 204, holdLogout: Bool = false, refreshStatus: Int = 200,
         expiredOriginal: Bool = false, heldLoginStatus: Int = 200, originalUserID: UUID? = nil,
         refreshFailureCode: URLError.Code? = nil, invalidationDirectory: URL? = nil,
         fallbackInvalidationDirectory: URL? = nil) throws {
        registry = SupabaseAuthClientRegistry(invalidationDirectory: invalidationDirectory,
            fallbackInvalidationDirectory: fallbackInvalidationDirectory)
        let host = "auth-\(UUID().uuidString.lowercased()).example.invalid"
        config = SupabaseConfig(projectURL: URL(string: "https://\(host)")!, publishableKey: "synthetic-publishable", productImageAPIBaseURL: nil)
        original = Self.session(userID: originalUserID?.uuidString ?? "11111111-2222-4333-8444-555555555555", suffix: "original", expired: expiredOriginal)
        refreshed = Self.session(userID: originalUserID?.uuidString ?? "11111111-2222-4333-8444-555555555555", suffix: "old-refresh")
        newLogin = Self.session(userID: sameUserForNewLogin ? (originalUserID?.uuidString ?? "11111111-2222-4333-8444-555555555555") : "66666666-7777-4888-8999-000000000000", suffix: "new-login")
        storageKey = "sb-\(host.split(separator: ".")[0])-auth-token"
        try storage.store(key: storageKey, value: JSONEncoder().encode(original))
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase; encoder.dateEncodingStrategy = .iso8601
        transport = AuthLifecycleTransport(refreshed: try encoder.encode(refreshed), newLogin: try encoder.encode(newLogin),
            oldLogin: try encoder.encode(Self.session(userID: originalUserID?.uuidString ?? "11111111-2222-4333-8444-555555555555", suffix: "old-sign-in")),
            holdFirstLogin: holdFirstLogin, logoutStatus: logoutStatus, holdLogout: holdLogout, refreshStatus: refreshStatus, heldLoginStatus: heldLoginStatus, refreshFailureCode: refreshFailureCode)
        AuthLifecycleURLProtocol.registry.register(host: host, transport: transport)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthLifecycleURLProtocol.self]
        session = URLSession(configuration: configuration)
        provider = SupabaseClientProvider(config: config, authStorage: storage, session: session, autoRefreshToken: false, authRegistry: registry)
    }

    func makeProvider() -> SupabaseClientProvider {
        SupabaseClientProvider(config: config, authStorage: storage, session: session, autoRefreshToken: false, authRegistry: registry)
    }

    func makeIndependentSDKClient() -> SupabaseClient {
        SupabaseClient(supabaseURL: config.projectURL, supabaseKey: config.publishableKey, options: .init(auth: .init(storage: storage, autoRefreshToken: false, emitLocalSessionAsInitialSession: true), global: .init(session: session)))
    }

    func makeNativeSignInService() -> SupabaseAuthService {
        SupabaseAuthService(provider: provider, googleSignIn: { client, _ in
            try await client.auth.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic-native-login"))
        })
    }

    private static func session(userID: String, suffix: String, expired: Bool = false) -> Session {
        let user = User(id: UUID(uuidString: userID)!, appMetadata: [:], userMetadata: [:], aud: "authenticated", email: "\(suffix)@example.invalid", createdAt: Date(timeIntervalSince1970: 1_700_000_000), updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        return Session(accessToken: "synthetic-access-\(suffix)", tokenType: "bearer", expiresIn: 3600, expiresAt: Date().timeIntervalSince1970 + (expired ? -60 : 3600), refreshToken: "synthetic-refresh-\(suffix)", user: user)
    }
}

#if DEBUG && targetEnvironment(simulator)
nonisolated private final class FaultedNativeAuthStorage: AuthLocalStorage, @unchecked Sendable {
    private let storage = SupabaseAuthLocalStorage(usesSimulatorFallback: false)
    private let namespace = "test-auth-\(UUID().uuidString)-"
    private let lock = NSLock()
    private var deletionFailure: String?

    func failDeletion(of key: String?) { lock.withLock { deletionFailure = key } }

    func store(key: String, value: Data) throws {
        try storage.store(key: namespace + key, value: value)
    }

    func retrieve(key: String) throws -> Data? {
        try storage.retrieve(key: namespace + key)
    }

    func remove(key: String) throws {
        if lock.withLock({ deletionFailure == key }) {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
        }
        try storage.remove(key: namespace + key)
    }
}
#endif

nonisolated private final class AuthLifecycleMemoryStorage: AuthLocalStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var removalFailureKey: String?
    private var retrievalFailureKey: String?
    func failRetrieval(key: String?) { lock.withLock { retrievalFailureKey = key } }
    private var ignoredRemovalKey: String?
    private var storeFailureKey: String?
    func failRemoval(key: String?) { lock.withLock { removalFailureKey = key } }
    func ignoreRemoval(key: String?) { lock.withLock { ignoredRemovalKey = key } }
    func failStore(key: String?) { lock.withLock { storeFailureKey = key } }
    func store(key: String, value: Data) throws {
        try lock.withLock {
            if storeFailureKey == key { throw CocoaError(.fileWriteUnknown) }
            values[key] = value
        }
    }
    func retrieve(key: String) throws -> Data? {
        try lock.withLock {
            if retrievalFailureKey == key { throw CocoaError(.fileReadNoPermission) }
            return values[key]
        }
    }
    func remove(key: String) throws {
        try lock.withLock {
            if removalFailureKey == key { throw CocoaError(.fileWriteNoPermission) }
            if ignoredRemovalKey != key { _ = values.removeValue(forKey: key) }
        }
    }
}

nonisolated private final class AuthLifecycleTransport: @unchecked Sendable {
    let deviceStatusStarted = XCTestExpectation(description: "Real device status RPC held")
    let refreshStarted = XCTestExpectation(description: "Real SDK refresh HTTP started")
    let secondRefreshStarted = XCTestExpectation(description: "Replacement SDK refresh HTTP started")
    let loginStarted = XCTestExpectation(description: "Real SDK sign-in HTTP started")
    let logoutStarted = XCTestExpectation(description: "Real SDK logout HTTP started")
    private let lock = NSLock()
    private var pendingRefresh: [Int: AuthLifecycleURLProtocol] = [:]
    private var refreshCount = 0
    private var totalRequestCount = 0
    var requestCount: Int { lock.withLock { totalRequestCount } }
    private var refreshOffline = false
    private var rejectUserRead = false
    private var pendingLogin: AuthLifecycleURLProtocol?
    private var loginCount = 0
    private var observedLogoutScopes: [String] = []
    private var logoutObserver: (@Sendable (URLRequest) -> Void)?
    private var heldDeviceStatus: AuthLifecycleURLProtocol?
    private var heldDeviceStatusActive = true
    private var nextDeviceStatusHold: (active: Bool, entered: XCTestExpectation)?
    private var deviceStatusCount = 0
    var deviceStatusRequestCount: Int { lock.withLock { deviceStatusCount } }
    private let refreshed: Data
    private let newLogin: Data
    private let oldLogin: Data
    private let holdFirstLogin: Bool
    private let logoutStatus: Int
    private let holdLogout: Bool
    private let refreshStatus: Int
    private let refreshFailureCode: URLError.Code?
    private let heldLoginStatus: Int
    var refreshRequestCount: Int { lock.withLock { refreshCount } }
    var logoutScopes: [String] { lock.withLock { observedLogoutScopes } }
    init(refreshed: Data, newLogin: Data, oldLogin: Data, holdFirstLogin: Bool,
         logoutStatus: Int, holdLogout: Bool, refreshStatus: Int, heldLoginStatus: Int, refreshFailureCode: URLError.Code? = nil) {
        self.refreshed = refreshed; self.newLogin = newLogin; self.oldLogin = oldLogin
        self.holdFirstLogin = holdFirstLogin; self.logoutStatus = logoutStatus
        self.holdLogout = holdLogout; self.refreshStatus = refreshStatus; self.heldLoginStatus = heldLoginStatus
        self.refreshFailureCode = refreshFailureCode
    }
    func start(_ request: AuthLifecycleURLProtocol) {
        lock.withLock { totalRequestCount += 1 }
        guard let url = request.request.url else { return }
        if url.lastPathComponent == "token" && url.query?.contains("refresh_token") == true {
            if lock.withLock({ refreshOffline }) {
                request.client?.urlProtocol(request, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let index = lock.withLock {
                let index = refreshCount
                refreshCount += 1
                pendingRefresh[index] = request
                return index
            }
            if index == 0 { refreshStarted.fulfill() }
            if index == 1 { secondRefreshStarted.fulfill() }
            if index > 0, let refreshFailureCode {
                lock.withLock { _ = pendingRefresh.removeValue(forKey: index) }
                request.client?.urlProtocol(request, didFailWithError: URLError(refreshFailureCode))
            } else if index > 0 && refreshStatus >= 400 {
                lock.withLock { _ = pendingRefresh.removeValue(forKey: index) }
                request.respond(status: refreshStatus, data: responseData(status: refreshStatus, success: refreshed))
            }
        } else if url.lastPathComponent == "token" && url.query?.contains("id_token") == true {
            let shouldHold = lock.withLock {
                loginCount += 1
                if holdFirstLogin && loginCount == 1 { pendingLogin = request; return true }
                return false
            }
            if shouldHold { loginStarted.fulfill() }
            else { request.respond(status: 200, data: newLogin) }
        } else if url.lastPathComponent == "user" && lock.withLock({ rejectUserRead }) {
            request.respond(status: 400,
                data: Data(#"{"code":"session_not_found","message":"Session not found"}"#.utf8),
                headers: ["Content-Type": "application/json", "X-Supabase-Api-Version": "2024-01-01"])
        } else if url.lastPathComponent == "logout" {
            let scope = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "scope" }?.value ?? "missing"
            let observer = lock.withLock {
                observedLogoutScopes.append(scope)
                return logoutObserver
            }
            observer?(request.request)
            logoutStarted.fulfill()
            if !holdLogout { request.respond(status: logoutStatus, data: responseData(status: logoutStatus, success: Data())) }
        } else if url.lastPathComponent == "shop_device_status_for_shop" {
            let (index, extraHold) = lock.withLock { () -> (Int, XCTestExpectation?) in
                let index = deviceStatusCount
                deviceStatusCount += 1
                if index == 0 { heldDeviceStatus = request; heldDeviceStatusActive = true }
                else if let extra = nextDeviceStatusHold {
                    heldDeviceStatus = request; heldDeviceStatusActive = extra.active
                    nextDeviceStatusHold = nil
                    return (index, extra.entered)
                }
                return (index, nil)
            }
            if index == 0 { deviceStatusStarted.fulfill() }
            else if let extraHold { extraHold.fulfill() }
            else { request.respond(status: 200, data: deviceStatusData(active: index > 1)) }
        } else {
            request.client?.urlProtocol(request, didFailWithError: URLError(.unsupportedURL))
        }
    }
    func observeLogout(_ observer: (@Sendable (URLRequest) -> Void)?) {
        lock.withLock { logoutObserver = observer }
    }
    func releaseRefresh(index: Int = 0) {
        let request = lock.withLock { pendingRefresh.removeValue(forKey: index) }
        if let request, let refreshFailureCode {
            request.client?.urlProtocol(request, didFailWithError: URLError(refreshFailureCode))
            return
        }
        request?.respond(status: refreshStatus, data: responseData(status: refreshStatus, success: refreshed))
    }

    func setRefreshOffline(_ value: Bool) { lock.withLock { refreshOffline = value } }

    func rejectUserReadAsMissingSession() { lock.withLock { rejectUserRead = true } }

    func rejectRefreshAsRevoked() -> Bool {
        guard let request = lock.withLock({ pendingRefresh.removeValue(forKey: 0) }) else { return false }
        let versionHeader = "X-Supabase-Api-Version"
        let expectedVersion = "2024-01-01"
        request.respond(status: 400,
            data: Data(#"{"code":"refresh_token_not_found","message":"Refresh token not found"}"#.utf8),
            headers: ["Content-Type": "application/json", versionHeader: expectedVersion])
        return request.request.value(forHTTPHeaderField: versionHeader) == expectedVersion
    }
    func releaseLogin() {
        let request = lock.withLock { let value = pendingLogin; pendingLogin = nil; return value }
        request?.respond(status: heldLoginStatus, data: responseData(status: heldLoginStatus, success: oldLogin))
    }
    func holdNextDeviceStatus(active: Bool, entered: XCTestExpectation) {
        lock.withLock { nextDeviceStatusHold = (active, entered) }
    }
    func rejectDeviceStatus(status: Int, data: Data) {
        let request = lock.withLock { let value = heldDeviceStatus; heldDeviceStatus = nil; return value }
        request?.respond(status: status, data: data)
    }
    func releaseDeviceStatus() {
        let (request, active) = lock.withLock { let value = heldDeviceStatus; heldDeviceStatus = nil; return (value, heldDeviceStatusActive) }
        request?.respond(status: 200, data: deviceStatusData(active: active))
    }
    private func deviceStatusData(active: Bool) -> Data {
        Data((active ? #"{"ok":true,"status":"active","code":"active","can_write":true}"#
                    : #"{"ok":false,"status":"revoked","code":"revoked","can_write":false}"#).utf8)
    }
    private func responseData(status: Int, success: Data) -> Data {
        status < 400 ? success : Data(#"{"code":"synthetic_test_error","message":"synthetic controlled error"}"#.utf8)
    }
}

nonisolated private final class AuthLifecycleRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [String: AuthLifecycleTransport] = [:]
    func register(host: String, transport: AuthLifecycleTransport) { lock.withLock { transports[host] = transport } }
    func transport(host: String) -> AuthLifecycleTransport? { lock.withLock { transports[host] } }
}

nonisolated private final class AuthLifecycleURLProtocol: URLProtocol, @unchecked Sendable {
    static let registry = AuthLifecycleRegistry()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let host = request.url?.host, let transport = Self.registry.transport(host: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        transport.start(self)
    }
    override func stopLoading() {}
    func respond(status: Int, data: Data, headers: [String: String] = ["Content-Type": "application/json"]) {
        guard let url = request.url else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

nonisolated private final class DeviceAuthorizationPublicationObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []
    func record(_ value: Bool) { lock.withLock { recorded.append(value) } }
    var values: [Bool] { lock.withLock { recorded } }
}
