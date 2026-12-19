import CryptoKit
import Foundation
import Security
import Supabase

nonisolated enum SupabaseOAuthRedirect {
    static let scheme = "com.niwcyber.iosmerchandisecontrol"
    static let url = URL(string: "\(scheme)://login-callback")!
}

/// Binds a local UUID value to an actually successful SDK session-storage read.
/// No session bytes, tokens or authority are stored in this witness.
nonisolated struct SupabaseLocalAuthReadWitness: Equatable, Sendable {
    let generation: UUID
    let readEpoch: UUID
    let ownerUserID: UUID
}

nonisolated struct SupabaseAuthClientSnapshot: Sendable {
    let generation: UUID
    let client: SupabaseClient
}

final class SupabaseClientProvider: @unchecked Sendable {
    let config: SupabaseConfig
    let redirectURL: URL
    private let authGroup: SupabaseAuthClientGroup
    nonisolated private let activeSnapshot: SupabaseAuthActiveSnapshot

    // Foreground and background providers share the same active SDK generation.
    nonisolated var client: SupabaseClient { activeSnapshot.read().client }
    var authSnapshot: SupabaseAuthClientSnapshot { authGroup.snapshot }

    init(
        config: SupabaseConfig,
        redirectURL: URL = SupabaseOAuthRedirect.url,
        authStorage: (any AuthLocalStorage)? = nil,
        session: URLSession = .shared,
        autoRefreshToken: Bool = true,
        authRegistry: SupabaseAuthClientRegistry? = nil
    ) {
        self.config = config
        self.redirectURL = redirectURL
        let group = (authRegistry ?? .shared).group(
            config: config, redirectURL: redirectURL,
            storage: authStorage ?? SupabaseAuthLocalStorage(),
            session: session, autoRefreshToken: autoRefreshToken
        )
        self.authGroup = group
        self.activeSnapshot = group.snapshotStorage
    }

    func acceptsAuthGeneration(_ generation: UUID) -> Bool {
        authGroup.fence.accepts(generation)
    }

    func acceptsAuthBoundaryEvent(_ generation: UUID) -> Bool {
        authGroup.fence.accepts(generation, allowRemovedSession: true)
    }

    func acceptsAuthReadFailure(_ error: any Error, generation: UUID) -> Bool {
        if case .sessionMissing? = error as? AuthError {
            return acceptsAuthBoundaryEvent(generation)
        }
        return acceptsAuthGeneration(generation)
    }

    var localIdentityReadWitness: SupabaseLocalAuthReadWitness? {
        authGroup.fence.localIdentityReadWitness
    }

    func acceptsLocalIdentityReadWitness(_ witness: SupabaseLocalAuthReadWitness) -> Bool {
        authGroup.fence.acceptsLocalIdentityReadWitness(witness)
    }

    func requiresReauthentication(generation: UUID) -> Bool {
        reauthenticationFailure(generation: generation) != nil
    }

    func reauthenticationFailure(generation: UUID) -> SupabaseAuthServiceError? {
        authGroup.fence.reauthenticationFailure(generation: generation)
    }

    /// Only an actual SDK refresh HTTP 401 is definitive here. The caller
    /// captures this generation before awaiting that refresh. Missing sessions,
    /// storage errors, transport errors and response text cannot revoke it.
    func recordSessionReadFailure(_ error: any Error, generation: UUID) {
        guard let authError = error as? AuthError,
              case let .api(_, _, _, response) = authError, response.statusCode == 401,
              let url = response.url, url.scheme == config.projectURL.scheme,
              url.host == config.projectURL.host, url.port == config.projectURL.port,
              url.path == config.projectURL.appendingPathComponent("auth/v1/token").path,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
                  $0.name == "grant_type" && $0.value == "refresh_token"
              }) == true,
              authGroup.fence.requireReauthentication(generation: generation) else { return }
        authGroup.publishCurrentSnapshot()
    }

    /// Internal manual-write boundary: use the same SDK session and HTTP session,
    /// but place the exact-body CAS after the final auth await. No SDK fetch wrapper
    /// is called here, so it cannot perform a second auth await after this fence.
    func performManualRequest(
        _ request: URLRequest,
        snapshot: SupabaseAuthClientSnapshot,
        scope: Task126VerifiedOwnerStoreScope,
        validateScope: @MainActor @Sendable () throws -> Void,
        beforeDispatch: @MainActor @Sendable (URLRequest) throws -> Void
    ) async throws -> (Data, URLResponse) {
        guard Task126OwnerStoreGate.currentAutomaticScope == scope,
              acceptsAuthGeneration(snapshot.generation),
              let url = request.url,
              url.scheme == config.projectURL.scheme,
              url.host == config.projectURL.host, url.port == config.projectURL.port,
              url.path.hasPrefix(config.projectURL.appendingPathComponent("rest/v1").path + "/"),
              request.httpBodyStream == nil else {
            throw LocalPendingManualDispatchError.staleBatch
        }
        try validateScope()
        let session: Session
        do {
            session = try await snapshot.client.auth.session
        } catch {
            guard acceptsAuthReadFailure(error, generation: snapshot.generation) else { throw CancellationError() }
            recordSessionReadFailure(error, generation: snapshot.generation)
            if let authError = error as? AuthError {
                switch authError {
                case .sessionMissing: throw SupabaseTransportClientError.sessionMissing
                case .api(_, _, _, let response):
                    throw AutomaticSyncFailure.http(status: response.statusCode,
                        retryAfterUntil: SupabaseTransportClient.retryAfterUntil(
                            response.value(forHTTPHeaderField: "Retry-After"), now: Date()))
                default: break
                }
            }
            throw AutomaticSyncFailure.classify(error)
        }
        try Task.checkCancellation()
        guard acceptsAuthGeneration(snapshot.generation),
              Task126OwnerStoreGate.currentAutomaticScope == scope,
              session.user.id == scope.ownerUserID,
              !session.accessToken.isEmpty,
              !session.accessToken.contains("\n"), !session.accessToken.contains("\r") else {
            throw LocalPendingManualDispatchError.staleBatch
        }
        try validateScope()
        var wire = request
        wire.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        // The synchronous callback persists only method/path/query/body in the
        // existing outbox. Credentials remain RAM-only and are never a receipt.
        try beforeDispatch(wire)
        // No further auth lookup, retry, encoder or callback precedes this HTTP call.
        return try await authGroup.httpSession.data(for: wire)
    }

    func authClientChanges() -> AsyncStream<SupabaseAuthClientSnapshot> {
        authGroup.changes()
    }

    func beginSignOut() throws -> SupabaseAuthClientSnapshot {
        let retiring = authGroup.snapshot
        if try authGroup.fence.beginSignOut(retiring.generation) { return retiring }

        // The retiring SDK may still read its credential synchronously. Finish
        // the verified local purge before allowing it to start any HTTP work.
        let session = retiring.client.auth.currentSession
        do {
            try authGroup.fence.purgeForUnrecordedSignOut(retiring.generation)
            guard let session else { return retiring }
            return try authGroup.makePurgedSignOutClient(session: session, generation: retiring.generation)
        } catch {
            authGroup.fence.rejectUnrecordedSignOut(retiring.generation)
            throw error
        }
    }

    func finishSignOut(_ snapshot: SupabaseAuthClientSnapshot) async throws -> UUID {
        do {
            try authGroup.fence.finishSignOut(snapshot.generation)
        } catch {
            let replacement = await authGroup.rotateIfNeeded()
            throw SupabaseAuthGenerationFailure(generation: replacement.generation, underlying: error)
        }
        return await authGroup.rotateIfNeeded().generation
    }

    func prepareInteractiveSignIn() async throws -> SupabaseAuthClientSnapshot {
        try authGroup.fence.prepareInteractiveSignIn()
        return await authGroup.rotateIfNeeded()
    }
}

// Registry scope is the SDK session storage key, including the background provider.
// Tests can use a fresh registry to model a process restart on the same storage.
final class SupabaseAuthClientRegistry {
    static let shared = SupabaseAuthClientRegistry()
    private var groups: [String: SupabaseAuthClientGroup] = [:]
    private let invalidationDirectory: URL?
    private let fallbackInvalidationDirectory: URL?

    init(invalidationDirectory: URL? = nil, fallbackInvalidationDirectory: URL? = nil) {
        self.invalidationDirectory = invalidationDirectory
        self.fallbackInvalidationDirectory = fallbackInvalidationDirectory
    }

    fileprivate func group(
        config: SupabaseConfig, redirectURL: URL, storage: any AuthLocalStorage,
        session: URLSession, autoRefreshToken: Bool
    ) -> SupabaseAuthClientGroup {
        let host = config.projectURL.host ?? ""
        let key = "sb-\(host.split(separator: ".")[0])-auth-token"
        if let existing = groups[key] { return existing }
#if DEBUG && targetEnvironment(simulator)
        (storage as? SupabaseAuthLocalStorage)?.discardHistoricalMirror(sessionKey: key)
#endif
        let usesAppDirectories = invalidationDirectory == nil && storage is SupabaseAuthLocalStorage
        let directory = invalidationDirectory ?? (usesAppDirectories
            ? URL.applicationSupportDirectory.appendingPathComponent("AuthSessionInvalidation", isDirectory: true)
            : nil)
        let fallbackDirectory = fallbackInvalidationDirectory ?? (usesAppDirectories
            ? URL.libraryDirectory.appendingPathComponent("AuthSessionRevocation", isDirectory: true)
            : nil)
        let invalidation = directory.map {
            SupabaseAuthInvalidation(directory: $0, fallbackDirectory: fallbackDirectory, key: key)
        }
        let group = SupabaseAuthClientGroup(config: config, redirectURL: redirectURL,
            storage: storage, storageKey: key, invalidation: invalidation,
            session: session, autoRefreshToken: autoRefreshToken)
        groups[key] = group
        return group
    }
}

// Preserve the original Sendable client-read contract without accessing mutable actor state.
nonisolated private final class SupabaseAuthActiveSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: SupabaseAuthClientSnapshot

    init(_ snapshot: SupabaseAuthClientSnapshot) { self.snapshot = snapshot }

    func read() -> SupabaseAuthClientSnapshot { lock.withLock { snapshot } }
    func replace(_ snapshot: SupabaseAuthClientSnapshot) {
        lock.withLock { self.snapshot = snapshot }
    }
}

private final class SupabaseAuthClientGroup {
    let httpSession: URLSession
    let fence: SupabaseAuthStorageFence
    let snapshotStorage: SupabaseAuthActiveSnapshot
    private(set) var snapshot: SupabaseAuthClientSnapshot {
        get { snapshotStorage.read() }
        set { snapshotStorage.replace(newValue) }
    }
    private let storageKey: String
    private let makeClient: (UUID, (any AuthLocalStorage)?) -> SupabaseClient
    private var observers: [UUID: AsyncStream<SupabaseAuthClientSnapshot>.Continuation] = [:]

    init(config: SupabaseConfig, redirectURL: URL, storage: any AuthLocalStorage,
         storageKey: String, invalidation: SupabaseAuthInvalidation?, session: URLSession, autoRefreshToken: Bool) {
        let fence = SupabaseAuthStorageFence(storage: storage, sessionKey: storageKey, invalidation: invalidation)
        self.httpSession = session
        self.fence = fence
        self.storageKey = storageKey
        let makeClient: (UUID, (any AuthLocalStorage)?) -> SupabaseClient = { generation, transientStorage in
            SupabaseClient(supabaseURL: config.projectURL, supabaseKey: config.publishableKey,
                options: .init(auth: .init(
                    storage: transientStorage ?? SupabaseGenerationStorage(fence: fence, generation: generation),
                    redirectToURL: redirectURL, storageKey: storageKey,
                    autoRefreshToken: transientStorage == nil && autoRefreshToken, emitLocalSessionAsInitialSession: true
                ), global: .init(session: session)))
        }
        self.makeClient = makeClient
        self.snapshotStorage = SupabaseAuthActiveSnapshot(
            .init(generation: fence.generation, client: makeClient(fence.generation, nil))
        )
    }

    func makePurgedSignOutClient(session: Session, generation: UUID) throws -> SupabaseAuthClientSnapshot {
        let storage = try SupabaseSignOutStorage(session: session, key: storageKey)
        return .init(generation: generation, client: makeClient(generation, storage))
    }

    func changes() -> AsyncStream<SupabaseAuthClientSnapshot> {
        AsyncStream { continuation in
            let id = UUID()
            observers[id] = continuation
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in self?.observers.removeValue(forKey: id) }
            }
        }
    }

    func publishCurrentSnapshot() {
        for observer in observers.values { observer.yield(snapshot) }
    }

    func rotateIfNeeded() async -> SupabaseAuthClientSnapshot {
        guard snapshot.generation != fence.generation else { return snapshot }
        let retired = snapshot.client
        snapshot = .init(generation: fence.generation, client: makeClient(fence.generation, nil))
        let replacement = snapshot
        for observer in observers.values { observer.yield(replacement) }
        await retired.auth.stopAutoRefresh()
        // A newer interactive generation can start during this await.
        return replacement
    }
}

// Used only for SDK local-device logout after persisted credentials are gone.
// This client never becomes the active snapshot and cannot restore a session.
nonisolated private final class SupabaseSignOutStorage: AuthLocalStorage, @unchecked Sendable {
    private let lock = NSLock()
    private let key: String
    private var data: Data?

    init(session: Session, key: String) throws {
        var retiring = session
        retiring.providerToken = nil
        retiring.providerRefreshToken = nil
        retiring.refreshToken = ""
        self.key = key
        data = try JSONEncoder().encode(retiring)
    }

    func retrieve(key: String) throws -> Data? {
        lock.withLock { key == self.key ? data : nil }
    }

    func store(key: String, value: Data) throws {
        // SDK migration may re-encode reads. The one-shot copy stays immutable.
    }

    func remove(key: String) throws {
        guard key == self.key else { return }
        lock.withLock { data = nil }
    }
}

nonisolated struct SupabaseAuthGenerationFailure: Error, @unchecked Sendable {
    let generation: UUID
    let underlying: Error
}

nonisolated private enum SupabaseAuthStorageFenceError: Error {
    case localSessionRemovalFailed
}

// Stores only the absence of authority. No session identifier or credentials are written here.
nonisolated private struct SupabaseAuthInvalidation {
    private let file: URL
    private let fallback: URL?

    init(directory: URL, fallbackDirectory: URL?, key: String) {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        file = directory.appendingPathComponent(digest)
        fallback = fallbackDirectory?.appendingPathComponent(digest, isDirectory: true)
    }

    var blocksRestoration: Bool {
        isPresentOrUnreadable(file) || (fallback.map(isPresentOrUnreadable) ?? false)
    }

    private func isPresentOrUnreadable(_ marker: URL) -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: marker.path)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        } catch {
            return true
        }
    }

    func record() throws {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file, options: .atomic)
        } catch {
            guard let fallback else { throw error }
            // A directory entry in Library does not require the primary directory
            // or an atomic file write. Both paths still share the app volume.
            try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        }
    }

    func clear() throws {
        var failure: (any Error)?
        for marker in [file, fallback].compactMap({ $0 }) where isPresentOrUnreadable(marker) {
            do {
                try FileManager.default.removeItem(at: marker)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
    }
}

// Store/remove and generation changes use the same lock. A retired SDK refresh
// can finish and emit an event, but it cannot overwrite or delete a newer login.
nonisolated private final class SupabaseAuthStorageFence: @unchecked Sendable {
    private static let localRemovalFailure = SupabaseAuthServiceError.unknown(message: "Local session removal failed")
    private let lock = NSLock()
    private let storage: any AuthLocalStorage
    private let sessionKey: String
    private let invalidation: SupabaseAuthInvalidation?
    private var sessionRemovalRequested: Bool
    private var currentGeneration = UUID()
    private var signingOut = false
    private var blocked = false
    private var reauthenticationError: SupabaseAuthServiceError?
    private var localIdentityReadEpoch = UUID()
    private var sessionReadDigest: Data?
    private var sessionReadOwner: UUID?
    private var sessionReadUnavailable = false

    var localIdentityReadWitness: SupabaseLocalAuthReadWitness? {
        lock.withLock {
            guard !signingOut, !blocked, sessionReadDigest != nil, !sessionReadUnavailable,
                  let owner = sessionReadOwner else { return nil }
            return SupabaseLocalAuthReadWitness(generation: currentGeneration, readEpoch: localIdentityReadEpoch, ownerUserID: owner)
        }
    }
    func acceptsLocalIdentityReadWitness(_ witness: SupabaseLocalAuthReadWitness) -> Bool {
        lock.withLock {
            witness.generation == currentGeneration && witness.readEpoch == localIdentityReadEpoch
                && !signingOut && !blocked && sessionReadDigest != nil && sessionReadOwner == witness.ownerUserID
        }
    }
    func reauthenticationFailure(generation: UUID) -> SupabaseAuthServiceError? {
        lock.withLock { generation == currentGeneration ? reauthenticationError : nil }
    }
    func requireReauthentication(generation: UUID) -> Bool {
        withStorageMutation {
            lock.withLock {
                guard generation == currentGeneration, !signingOut, !blocked, !sessionRemovalRequested else { return false }
                invalidateLocalIdentityRead()
                blocked = true
                reauthenticationError = .sessionMissing
                // Preserve credentials only when cold restoration can be denied.
                do {
                    try invalidation?.record()
                } catch {
                    do {
                        try removePersistedSession()
                    } catch {
                        reauthenticationError = Self.localRemovalFailure
                    }
                }
                return true
            }
        }
    }
    private func invalidateLocalIdentityRead() {
        localIdentityReadEpoch = UUID()
        sessionReadDigest = nil
        sessionReadOwner = nil
        sessionReadUnavailable = false
    }

    init(storage: any AuthLocalStorage, sessionKey: String, invalidation: SupabaseAuthInvalidation?) {
        self.storage = storage
        self.sessionKey = sessionKey
        self.invalidation = invalidation
        sessionRemovalRequested = invalidation?.blocksRestoration ?? false
    }
    var generation: UUID { lock.withLock { currentGeneration } }
    func accepts(_ generation: UUID, allowRemovedSession: Bool = false) -> Bool {
        lock.withLock {
            generation == currentGeneration && !signingOut && !blocked
                && (allowRemovedSession || !sessionRemovalRequested)
        }
    }
    func beginSignOut(_ generation: UUID) throws -> Bool {
        try lock.withLock {
            guard generation == currentGeneration, !signingOut else { throw CancellationError() }
            invalidateLocalIdentityRead()
            reauthenticationError = nil
            signingOut = true
            // Persist the user's intent before handing control to the SDK. It
            // still needs to read the old credential to revoke this device.
            do {
                try invalidation?.record()
                return true
            } catch {
                return false
            }
        }
    }
    func purgeForUnrecordedSignOut(_ generation: UUID) throws {
        try withStorageMutation {
            try lock.withLock {
                guard generation == currentGeneration, signingOut else { throw CancellationError() }
                // Prevent all retiring SDK reads even before the verified purge.
                sessionRemovalRequested = true
                try removePersistedSession()
            }
        }
    }
    func rejectUnrecordedSignOut(_ generation: UUID) {
        lock.withLock {
            guard generation == currentGeneration, signingOut else { return }
            invalidateLocalIdentityRead()
            signingOut = false
            blocked = true
            reauthenticationError = Self.localRemovalFailure
        }
    }
    func finishSignOut(_ generation: UUID) throws {
        try withStorageMutation {
            try lock.withLock {
                guard generation == currentGeneration else { return }
                invalidateLocalIdentityRead()
                reauthenticationError = nil
                try? invalidation?.record()
                do {
                    try removePersistedSession()
                    try? invalidation?.clear()
                    blocked = false
                } catch {
                    blocked = true
                    signingOut = false
                    currentGeneration = UUID()
                    throw SupabaseAuthStorageFenceError.localSessionRemovalFailed
                }
                signingOut = false
                sessionRemovalRequested = false
                currentGeneration = UUID()
            }
        }
    }
    func prepareInteractiveSignIn() throws {
        try withStorageMutation {
            try lock.withLock {
                guard !signingOut else { throw CancellationError() }
                invalidateLocalIdentityRead()
                reauthenticationError = nil
                // A new SDK client bootstraps persisted sessions even with its
                // auto-refresh ticker disabled. Verify the retired session is gone
                // before creating the generation that will own the explicit login.
                try? invalidation?.record()
                do {
                    try removePersistedSession()
                    try invalidation?.clear()
                } catch {
                    blocked = true
                    throw SupabaseAuthStorageFenceError.localSessionRemovalFailed
                }
                blocked = false
                sessionRemovalRequested = false
                currentGeneration = UUID()
            }
        }
    }
    // Concrete defaults storage synchronously publishes observed changes. Reach
    // Main before taking the fence so a worker cannot hold it while waiting on
    // SwiftUI's update lock. Keep guards and persistence in one serialized unit.
    private func withStorageMutation<T>(_ operation: () throws -> T) rethrows -> T {
        if storage is SupabaseAuthLocalStorage, !Thread.isMainThread {
            return try DispatchQueue.main.sync(execute: operation)
        }
        return try operation()
    }
    private func removePersistedSession() throws {
        // The SDK retries its legacy migration on every read. A retained legacy
        // session or PKCE verifier must not revive the retired login after restart.
        var allKeysAbsent = true
        for key in [sessionKey, "supabase.session", "\(sessionKey)-code-verifier"] {
            do {
                try storage.remove(key: key)
                let absent = try (storage as? SupabaseAuthLocalStorage)?.isAbsentAfterRemoval(key: key)
                    ?? (storage.retrieve(key: key) == nil)
                if !absent { allKeysAbsent = false }
            } catch {
                allKeysAbsent = false
            }
        }
        guard allKeysAbsent else { throw SupabaseAuthStorageFenceError.localSessionRemovalFailed }
    }
    func retrieve(key: String, generation: UUID) throws -> Data? {
        try lock.withLock {
            guard generation == currentGeneration, !blocked, !sessionRemovalRequested else { return nil }
            do {
                let value = try storage.retrieve(key: key)
                if key == sessionKey {
                    if let value {
                        let digest = Data(SHA256.hash(data: value))
                        if let previous = sessionReadDigest, previous != digest { invalidateLocalIdentityRead() }
                        sessionReadDigest = digest
                        sessionReadOwner = (try? JSONDecoder().decode(Session.self, from: value))?.user.id
                        sessionReadUnavailable = false
                    } else {
                        // Absence is conclusive. A subsequent read error in this
                        // generation must not resurrect the preceding UUID.
                        invalidateLocalIdentityRead()
                    }
                }
                return value
            } catch {
                if key == sessionKey { sessionReadUnavailable = true }
                throw error
            }
        }
    }
    func store(key: String, value: Data, generation: UUID) throws {
        try withStorageMutation {
            try lock.withLock {
                guard generation == currentGeneration, !signingOut, !blocked, !sessionRemovalRequested else {
                    throw CancellationError()
                }
                if key == sessionKey { invalidateLocalIdentityRead() }
                try storage.store(key: key, value: value)
            }
        }
    }
    func remove(key: String, generation: UUID) throws {
        try withStorageMutation {
            try lock.withLock {
                guard generation == currentGeneration, !blocked else { throw CancellationError() }
                if key == sessionKey {
                    invalidateLocalIdentityRead()
                    sessionRemovalRequested = true
                    // SDK cleanup errors are swallowed before signedOut. If no
                    // denial was recorded and deletion fails, surface that local
                    // failure while continuing to prevent in-process authority.
                    let denialRecorded = (try? invalidation?.record()) != nil
                    do {
                        try removePersistedSession()
                        try? invalidation?.clear()
                    } catch {
                        if !denialRecorded { reauthenticationError = Self.localRemovalFailure }
                        throw error
                    }
                } else {
                    try storage.remove(key: key)
                }
            }
        }
    }
}

nonisolated private struct SupabaseGenerationStorage: AuthLocalStorage {
    let fence: SupabaseAuthStorageFence
    let generation: UUID
    func store(key: String, value: Data) throws { try fence.store(key: key, value: value, generation: generation) }
    func retrieve(key: String) throws -> Data? { try fence.retrieve(key: key, generation: generation) }
    func remove(key: String) throws { try fence.remove(key: key, generation: generation) }
}

struct SupabaseAuthLocalStorage: AuthLocalStorage {
    private static let keychainService = "supabase.gotrue.swift"
    private var keychainStorage: KeychainLocalStorage { KeychainLocalStorage(service: Self.keychainService) }

#if DEBUG && targetEnvironment(simulator)
    private let usesSimulatorFallback: Bool
    private let keychainFailureForTesting: OSStatus?

    init(usesSimulatorFallback: Bool? = nil, keychainFailureForTesting: OSStatus? = nil) {
        self.usesSimulatorFallback = usesSimulatorFallback ?? Self.simulatorFallbackRequested()
        self.keychainFailureForTesting = keychainFailureForTesting
    }

    // Historical Debug builds persisted a second copy even with a working Keychain.
    // Remove only this project's current and SDK legacy mirror when opening its client.
    func discardHistoricalMirror(sessionKey: String) {
        guard !usesSimulatorFallback else { return }
        let defaults = UserDefaults.standard
        let mirrors = [sessionKey, "supabase.session"].map(simulatorFallbackKey)
        let presentMirrors = mirrors.filter { defaults.object(forKey: $0) != nil }
        guard !presentMirrors.isEmpty else { return }
        for mirror in presentMirrors { defaults.removeObject(forKey: mirror) }
        defaults.synchronize()
    }
#endif

    func store(key: String, value: Data) throws {
        if isPKCECodeVerifierKey(key) {
            UserDefaults.standard.set(value, forKey: key)
            return
        }

#if DEBUG && targetEnvironment(simulator)
        if usesSimulatorFallback {
            try? keychainStorage.store(key: key, value: value)
            storeSimulatorFallback(key: key, value: value)
            return
        }
#endif
        try keychainStorage.store(key: key, value: value)
    }

    func retrieve(key: String) throws -> Data? {
        if isPKCECodeVerifierKey(key) {
            return UserDefaults.standard.data(forKey: key)
        }

#if DEBUG && targetEnvironment(simulator)
        if usesSimulatorFallback {
            if Self.simulatorFallbackRequested(), let value = simulatorFallbackValue(key: key) {
                return value
            }
            return (try? retrieveKeychainItem(key: key)) ?? simulatorFallbackValue(key: key)
        }
#endif
        return try retrieveKeychainItem(key: key)
    }

    func remove(key: String) throws {
        if isPKCECodeVerifierKey(key) {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }

#if DEBUG && targetEnvironment(simulator)
        if usesSimulatorFallback {
            removeSimulatorFallback(key: key)
            try? removeKeychainItem(key: key)
            return
        }
#endif
        try removeKeychainItem(key: key)
    }

    nonisolated func isAbsentAfterRemoval(key: String) throws -> Bool {
#if DEBUG && targetEnvironment(simulator)
        if usesSimulatorFallback, !isPKCECodeVerifierKey(key) {
            // Legacy fixture reads may use the mirror when SecItem is unavailable.
            // A revocation marker can only be cleared after separately verifying both stores.
            return try retrieveKeychainItem(key: key) == nil
                && UserDefaults.standard.object(forKey: simulatorFallbackKey(key)) == nil
        }
#endif
        return try retrieve(key: key) == nil
    }

    private func keychainQuery(key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key,
        ]
    }

    private func retrieveKeychainItem(key: String) throws -> Data? {
        var query = keychainQuery(key: key)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = keychainOperationStatus(SecItemCopyMatching(query as CFDictionary, &result))
        guard try Self.keychainOperationFoundItem(status) else {
            return nil
        }
        guard let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        return data
    }

    private func removeKeychainItem(key: String) throws {
        let status = keychainOperationStatus(SecItemDelete(keychainQuery(key: key) as CFDictionary))
        _ = try Self.keychainOperationFoundItem(status)
    }

    private func keychainOperationStatus(_ operation: @autoclosure () -> OSStatus) -> OSStatus {
#if DEBUG && targetEnvironment(simulator)
        if let keychainFailureForTesting { return keychainFailureForTesting }
#endif
        return operation()
    }

    // Login and logout verify absence. Preserve all Keychain failures other
    // than a confirmed missing item, including protected-data access errors.
    static func keychainOperationFoundItem(_ status: OSStatus) throws -> Bool {
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func isPKCECodeVerifierKey(_ key: String) -> Bool {
        key.hasSuffix("-code-verifier")
    }

#if DEBUG && targetEnvironment(simulator)
    private func storeSimulatorFallback(key: String, value: Data) {
        UserDefaults.standard.set(value, forKey: simulatorFallbackKey(key))
        UserDefaults.standard.synchronize()
    }

    private func simulatorFallbackValue(key: String) -> Data? {
        UserDefaults.standard.data(forKey: simulatorFallbackKey(key))
    }

    private func removeSimulatorFallback(key: String) {
        UserDefaults.standard.removeObject(forKey: simulatorFallbackKey(key))
        UserDefaults.standard.synchronize()
    }

    private func simulatorFallbackKey(_ key: String) -> String {
        "debug.simulator.\(key)"
    }

    private static func simulatorFallbackRequested() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        return isEnabled(environment["TASK115_IOS_SIMULATOR_AUTH_FALLBACK"])
            || isEnabled(environment["TEST_RUNNER_TASK115_IOS_SIMULATOR_AUTH_FALLBACK"])
    }

    private static func isEnabled(_ value: String?) -> Bool {
        guard let normalized = value?.lowercased() else { return false }
        return normalized == "1" || normalized == "true"
    }
#endif
}
