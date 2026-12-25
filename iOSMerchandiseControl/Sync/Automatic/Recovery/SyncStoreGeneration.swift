import Combine
import Foundation
import OSLog
import SwiftData
#if canImport(Darwin)
import Darwin
#endif

/// Different repositories can reopen a root while the previous SwiftData
/// stack is still alive. Serialize only admission to open and cleanup. SQLite
/// initialization and all ordinary reads and writes stay outside this lock.
private nonisolated final class GenerationStoreFiles: @unchecked Sendable {
    static let shared = GenerationStoreFiles()
    private struct Owner {
        let path: String
        weak var container: ModelContainer?
    }
    private let lock = NSLock()
    private var opening = [String: Int]()
    private var owners: [Owner] = []

    func open(at url: URL, make: () throws -> ModelContainer) rethrows -> ModelContainer {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        lock.withLock { opening[path, default: 0] += 1 }
        var result: ModelContainer?
        defer {
            lock.withLock {
                if let count = opening[path], count > 1 { opening[path] = count - 1 }
                else { opening.removeValue(forKey: path) }
                owners.removeAll { $0.container == nil }
                if let result { owners.append(Owner(path: path, container: result)) }
            }
        }
        let container = try make()
        result = container
        return container
    }

    /// Keep a family intact if a container still owns it or SQLite has not
    /// closed all descriptors yet. An inconclusive check defers cleanup too.
    func removeIfClosed(at url: URL, remove: () -> Void) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        lock.withLock {
            guard opening[path] == nil,
                  !owners.contains(where: { $0.path == path && $0.container != nil }),
                  Self.descriptorsClosed(path) else { return }
            remove()
        }
    }

    private static func descriptorsClosed(_ path: String) -> Bool {
        var family: [stat] = []
        for suffix in ["", "-wal", "-shm", "-journal"] {
            var info = stat()
            if Darwin.lstat(path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG else { return false }
                family.append(info)
            } else if errno != ENOENT { return false }
        }
        if family.isEmpty { return true }
        var limit = rlimit()
        guard Darwin.getrlimit(RLIMIT_NOFILE, &limit) == 0,
              limit.rlim_cur > 0, limit.rlim_cur <= 65_536 else { return false }
        for fd in 0..<Int32(limit.rlim_cur) {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else {
                if errno == EBADF { continue }
                return false
            }
            if family.contains(where: { $0.st_dev == info.st_dev && $0.st_ino == info.st_ino }) {
                return false
            }
        }
        return true
    }
}

nonisolated enum SyncStoreSchema {
    static var schema: Schema {
        Schema([
            Product.self,
            Supplier.self,
            ProductCategory.self,
            HistoryEntry.self,
            ProductPrice.self,
            SupabaseCatalogBaselineRun.self,
            SupabaseCatalogBaselineRecord.self,
            SyncEventOutboxEntry.self,
            LocalPendingChange.self
        ])
    }

    static func makeDefaultContainer() throws -> ModelContainer {
        let schema = schema
        return try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema)]
        )
    }

    static var defaultStoreURL: URL {
        let schema = schema
        return ModelConfiguration(schema: schema).url
    }

    static func makeFileBackedContainer(at storeURL: URL) throws -> ModelContainer {
        let schema = schema
        let configuration = ModelConfiguration(
            "sync-store-generation",
            schema: schema,
            url: storeURL,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try GenerationStoreFiles.shared.open(at: storeURL) {
            try ModelContainer(for: schema, configurations: [configuration])
        }
    }

    static func makeInMemoryContainer() throws -> ModelContainer {
        let schema = schema
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

nonisolated struct SyncStoreGenerationManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = "sync-store-generation-manifest-v2"

    let schemaVersion: String
    let generationID: UUID
    let relativeStorePath: String
    let accountHash: String
    let shopID: UUID
    let storeIdentity: LocalStoreIdentity
    let deviceIdentityHash: String
    let recoveryMode: AccountRecoveryJournalMode
    let checkpointBeforeDownload: ShopSyncRecoveryCheckpoint
    let checkpoint: ShopSyncRecoveryCheckpoint
    let localVerification: ShopSyncRecoveryLocalVerificationReceipt
    let baselineRunID: UUID
    let activatedAt: Date

    init(
        generationID: UUID,
        relativeStorePath: String,
        accountHash: String,
        shopID: UUID,
        storeIdentity: LocalStoreIdentity,
        deviceIdentityHash: String,
        recoveryMode: AccountRecoveryJournalMode,
        checkpointBeforeDownload: ShopSyncRecoveryCheckpoint,
        checkpoint: ShopSyncRecoveryCheckpoint,
        localVerification: ShopSyncRecoveryLocalVerificationReceipt,
        baselineRunID: UUID,
        activatedAt: Date = Date()
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.generationID = generationID
        self.relativeStorePath = relativeStorePath
        self.accountHash = accountHash
        self.shopID = shopID
        self.storeIdentity = storeIdentity
        self.deviceIdentityHash = deviceIdentityHash
        self.recoveryMode = recoveryMode
        self.checkpointBeforeDownload = checkpointBeforeDownload
        self.checkpoint = checkpoint
        self.localVerification = localVerification
        self.baselineRunID = baselineRunID
        self.activatedAt = activatedAt
    }
}

nonisolated struct SyncStoreRecoveryFinalization: Codable, Equatable, Sendable {
    static let currentSchemaVersion = "sync-store-recovery-finalization-v1"

    let schemaVersion: String
    let generationID: UUID
    let accountHash: String
    let shopID: UUID
    let storeIdentity: LocalStoreIdentity
    let deviceIdentityHash: String
    let checkpointDigest: String
    let watermark: Int64
    let baselineRunID: UUID

    init(manifest: SyncStoreGenerationManifest) throws {
        guard let watermark = manifest.checkpoint.maxEventID else {
            throw SyncStoreGenerationError.invalidManifest
        }
        self.schemaVersion = Self.currentSchemaVersion
        self.generationID = manifest.generationID
        self.accountHash = manifest.accountHash
        self.shopID = manifest.shopID
        self.storeIdentity = manifest.storeIdentity
        self.deviceIdentityHash = manifest.deviceIdentityHash
        self.checkpointDigest = manifest.checkpoint.checkpointDigest
        self.watermark = watermark
        self.baselineRunID = manifest.baselineRunID
    }

    func exactlyMatches(_ manifest: SyncStoreGenerationManifest) -> Bool {
        schemaVersion == Self.currentSchemaVersion
            && generationID == manifest.generationID
            && accountHash == manifest.accountHash
            && shopID == manifest.shopID
            && storeIdentity == manifest.storeIdentity
            && deviceIdentityHash == manifest.deviceIdentityHash
            && checkpointDigest == manifest.checkpoint.checkpointDigest
            && watermark == manifest.checkpoint.maxEventID
            && baselineRunID == manifest.baselineRunID
    }
}

nonisolated struct SyncStoreGenerationHandle: @unchecked Sendable {
    let generationID: UUID
    let storeURL: URL
    let relativeStorePath: String
    let accountHash: String
    let shopID: UUID
    let storeIdentity: LocalStoreIdentity
    let deviceIdentityHash: String
    let container: ModelContainer
}

nonisolated struct SyncStoreGenerationMutationFence: Equatable, Sendable {
    nonisolated struct FileState: Codable, Equatable, Sendable {
        let relativePath: String
        let fileSize: Int
        let allocatedSize: Int
        let modificationTimeBits: UInt64
        let systemFileNumber: UInt64
    }

    let generationID: UUID
    let files: [FileState]
}

nonisolated struct SyncStoreActiveMutationFence: Equatable, Sendable {
    let presentationID: String
    let files: [SyncStoreGenerationMutationFence.FileState]
}

private nonisolated struct PhysicalProofContextInput: Equatable, Sendable {
    let bindingData: Data?
    let selectedShopData: Data?
    let activeAccountUTF8: Data?
    let hasPendingReplacementJournal: Bool
    let confirmedDeviceDenial: Bool
    let files: [Data?]

    // Defaults data may bridge through Foundation storage. Keep an independent
    // byte identity for the captured input, including a distinct nil or empty.
    static func owned(_ data: Data?) -> Data? {
        data.map { value in
            value.withUnsafeBytes { buffer -> Data in
                guard let address = buffer.baseAddress else { return Data() }
                return Data(bytes: address, count: buffer.count)
            }
        }
    }

    func canRetain(contextSize: Int) -> Bool {
        var remaining = 128 * 1_024 - contextSize
        guard remaining >= 0 else { return false }
        for data in [bindingData, selectedShopData, activeAccountUTF8] + files {
            let count = data?.count ?? 0
            guard count <= remaining else { return false }
            remaining -= count
        }
        return true
    }
}

private nonisolated final class PhysicalProofContextEncoding: @unchecked Sendable {
    private let manifest: SyncStoreGenerationManifest
    private let lock = NSLock()
    private var encodedManifest: Data?
    private var readback: (input: PhysicalProofContextInput, bytes: Data)?

    init(manifest: SyncStoreGenerationManifest) { self.manifest = manifest }

    func encoded(_ input: PhysicalProofContextInput) throws -> Data {
        // Only deterministic encodings of captured, immutable inputs are
        // performed under this lock. All authority/file reads happen outside.
        lock.lock(); defer { lock.unlock() }
        if let readback, readback.input == input { return readback.bytes }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifestBytes: Data
        if let encodedManifest {
            manifestBytes = encodedManifest
        } else {
            manifestBytes = try encoder.encode(manifest)
            encodedManifest = manifestBytes
        }
        let binding = AccountBindingStore.decodeBindingData(input.bindingData)
        let selected = SelectedShopStore.decodeSelectedShopData(input.selectedShopData).map { shop in
            PhysicalBodyProofSelectedShopAuthority(shopID: shop.shopID,
                code: shop.code, name: shop.name, role: shop.role,
                status: shop.status, selectable: shop.selectable, canWrite: shop.canWrite)
        }
        let activeAccount = input.activeAccountUTF8.map { String(decoding: $0, as: UTF8.self) }
        let parts: [Data?] = [manifestBytes, try encoder.encode(binding),
            try encoder.encode(selected), try encoder.encode(activeAccount),
            try encoder.encode(input.hasPendingReplacementJournal),
            try encoder.encode(input.confirmedDeviceDenial)] + input.files
        let context = try encoder.encode(parts)
        // Larger contexts remain fully supported with the historical encoding.
        readback = input.canRetain(contextSize: context.count) ? (input, context) : nil
        return context
    }
}

nonisolated struct SyncStoreActiveGeneration: @unchecked Sendable {
    let container: ModelContainer
    let manifest: SyncStoreGenerationManifest?
    // Encoding reuse belongs to this exact immutable manifest value and
    // byte-identical fresh context captures of this active generation.
    private let physicalContextEncoding: PhysicalProofContextEncoding?

    init(container: ModelContainer, manifest: SyncStoreGenerationManifest?) {
        self.container = container
        self.manifest = manifest
        physicalContextEncoding = manifest.map { PhysicalProofContextEncoding(manifest: $0) }
    }

    fileprivate func encodedContextForPhysicalProof(_ input: PhysicalProofContextInput) throws -> Data {
        guard let physicalContextEncoding else {
            throw LocalCatalogPhysicalProofStore.Failure.unavailable
        }
        return try physicalContextEncoding.encoded(input)
    }

    var presentationID: String {
        manifest?.generationID.uuidString.lowercased() ?? "legacy-default-store"
    }
}

/// Immutable admission token captured together with the ModelContainer used
/// to build a sync runtime. It prevents a runtime created for generation G0
/// from entering the process-wide single flight after G1 has been activated.
nonisolated struct SyncStoreGenerationLease: Equatable, @unchecked Sendable {
    let presentationID: String
    let containerIdentity: ObjectIdentifier
}

/// In-memory identity of the one owned recovery that published this generation.
/// This retains only a UI host lifetime; it never grants a model/write lease.
nonisolated struct SyncSameScopeRecoveryHostPublication: Sendable {
    let progressInvocationID: UUID
    let retiringLease: SyncStoreGenerationLease
    let publishedLease: SyncStoreGenerationLease
    let recoveryIdentity: String

    @MainActor
    func retainedPresentationID(
        progressInvocationID: UUID,
        retiringLease: SyncStoreGenerationLease,
        currentLease: SyncStoreGenerationLease,
        presentationInvocationID: UUID,
        recoveryIdentity: String,
        claim: SyncAutomaticRecoveryAttemptClaim,
        task: Task<Void, Never>,
        stateStore: SyncStateStore
    ) -> String? {
        guard !task.isCancelled,
              self.progressInvocationID == progressInvocationID,
              self.retiringLease == retiringLease, publishedLease == currentLease,
              retiringLease.presentationID != currentLease.presentationID,
              self.recoveryIdentity == recoveryIdentity,
              stateStore.ownsPresentationInvocation(presentationInvocationID),
              stateStore.ownsAutomaticRecoveryAttempt(claim) else { return nil }
        return retiringLease.presentationID
    }
}

nonisolated enum SyncStoreGenerationError: Error, Equatable, Sendable {
    case baseDirectoryUnavailable
    case invalidManifest
    case activeStoreMissing
    case stagingAlreadyOpen
    case stagingScopeChanged
    case stagingStoreMissing
    case activationReadBackFailed
    case cleanupRequiresRelaunch
    case unavailable
    case staleGenerationLease
    case generationResourceBudgetExceeded
    case insufficientRecoveryDiskCapacity
    case defaultsConfigurationMismatch
    case stagingChangedAfterVerification
}

/// Test-only observation points around the single durable publication
/// boundary. Production passes the no-op default; the isolated Simulator
/// crash harness blocks at one of these points so the host can deliver a real
/// SIGKILL and verify the generation selected on relaunch.
nonisolated enum SyncStoreActivationBoundary: Equatable, Sendable {
    case beforeLocalWorkTransfer
    case afterLocalWorkPreparation
    case beforeManifestRename
    case afterManifestRename
}

/// Selected authority keeps every stored field except its refresh timestamp.
/// Values remain exact: do not route through LinkedShop's normalizing initializer.
private nonisolated struct PhysicalBodyProofSelectedShopAuthority: Encodable {
    let shopID: UUID
    let code: String?
    let name: String
    let role: String
    let status: String
    let selectable: Bool
    let canWrite: Bool
}

/// Owns the file-level generation protocol. It never unlinks a store opened in
/// the current process. Cleanup runs only after the active container has been
/// opened successfully, so a corrupt pointer cannot destroy the last usable
/// generation before recovery can inspect it.
nonisolated final class SyncStoreGenerationRepository: @unchecked Sendable {
    private static let maximumRetainedGenerationDirectories = 3
    private static let maximumCleanupDeletionsPerLaunch = 2
    private let fileManager: FileManager
    let baseDirectory: URL
    private let generationsDirectory: URL
    let manifestURL: URL
    let recoveryJournalURL: URL
    let recoveryFinalizationURL: URL
    private let legacyDefaultStoreURL: URL?
    let defaults: UserDefaults
    private let activationBoundaryProbe: @Sendable (SyncStoreActivationBoundary) -> Void
    private let activationDurabilityProbe: @Sendable () throws -> Void
    private let lock = NSLock()
    private var currentStaging: SyncStoreGenerationHandle?
    // Guarded by lock. Only exact, owned bytes of a fully validated manifest
    // may reuse its decoded value; every fence still reads the live file.
    private var activeFenceManifestReadback: (bytes: Data, manifest: SyncStoreGenerationManifest)?

    init(
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default,
        legacyDefaultStoreURL: URL? = nil,
        defaults: UserDefaults = .standard,
        activationBoundaryProbe: @escaping @Sendable (SyncStoreActivationBoundary) -> Void = { _ in },
        activationDurabilityProbe: @escaping @Sendable () throws -> Void = {}
    ) throws {
        self.fileManager = fileManager
        self.defaults = defaults
        self.activationBoundaryProbe = activationBoundaryProbe
        self.activationDurabilityProbe = activationDurabilityProbe
        self.legacyDefaultStoreURL = legacyDefaultStoreURL
            ?? (baseDirectory == nil ? SyncStoreSchema.defaultStoreURL : nil)
        if let baseDirectory {
            self.baseDirectory = baseDirectory.standardizedFileURL
        } else {
            guard let applicationSupport = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                throw SyncStoreGenerationError.baseDirectoryUnavailable
            }
            self.baseDirectory = applicationSupport
                .appendingPathComponent("SyncStoreGenerations", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
                .standardizedFileURL
        }
        self.generationsDirectory = self.baseDirectory
            .appendingPathComponent("generations", isDirectory: true)
        self.manifestURL = self.baseDirectory
            .appendingPathComponent("active-generation.json", isDirectory: false)
        self.recoveryJournalURL = self.baseDirectory
            .appendingPathComponent("recovery-journal.json", isDirectory: false)
        self.recoveryFinalizationURL = self.baseDirectory
            .appendingPathComponent("recovery-finalization.json", isDirectory: false)

        try fileManager.createDirectory(
            at: generationsDirectory,
            withIntermediateDirectories: true
        )
        AccountBindingStore.configureDurableRecoveryJournal(
            at: recoveryJournalURL,
            for: defaults
        )
    }

    func loadActive() throws -> SyncStoreActiveGeneration {
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            let container: ModelContainer
            if let legacyDefaultStoreURL {
                container = try SyncStoreSchema.makeFileBackedContainer(at: legacyDefaultStoreURL)
            } else {
                container = try SyncStoreSchema.makeDefaultContainer()
            }
            let active = SyncStoreActiveGeneration(
                container: container,
                manifest: nil
            )
            cleanupAfterOpeningDefaultStore()
            return active
        }
        let manifest = try decodeAndValidateManifest()
        let storeURL = try resolvedStoreURL(for: manifest)
        guard fileManager.fileExists(atPath: storeURL.path) else {
            throw SyncStoreGenerationError.activeStoreMissing
        }
        let container = try SyncStoreSchema.makeFileBackedContainer(at: storeURL)
        let bindingStore = AccountBindingStore(defaults: defaults)
        let hasRawJournal = bindingStore.hasPendingReplacementJournal
        let journal = bindingStore.pendingRecoveryJournal
        let recoveryFinalization = try decodeRecoveryFinalizationIfPresent()
        let isRecoveryFinalized = recoveryFinalization?.exactlyMatches(manifest) == true
        let requiresActivationProof: Bool
        if isRecoveryFinalized {
            // The marker is written only after checkpoint C and fsynced before
            // the journal can be cleared. Later ordinary local mutations make
            // the original digest stale, so a finalized live generation needs
            // structural validation rather than immutable snapshot equality.
            requiresActivationProof = false
        } else if hasRawJournal, let journal {
            switch journal.phase {
            case .activated:
                guard Self.journal(journal, exactlyMatches: manifest) else {
                    throw SyncStoreGenerationError.invalidManifest
                }
                requiresActivationProof = true
            case .verified:
                if journal.generationID == manifest.generationID {
                    guard Self.journal(journal, exactlyMatches: manifest) else {
                        throw SyncStoreGenerationError.invalidManifest
                    }
                    requiresActivationProof = true
                } else {
                    // Activation of G2 may fail after the atomic rename and
                    // restore the prior G1 pointer while the durable journal
                    // still names verified G2. G1 remains the coherent old
                    // generation behind the privacy gate and must stay usable
                    // for a bounded retry.
                    requiresActivationProof = false
                }
            case .prepared, .staging:
                // A new recovery can legitimately be staging while the prior
                // committed generation remains the readable old generation.
                requiresActivationProof = false
            }
        } else {
            // A generation without a matching post-checkpoint-C marker must
            // retain an exact durable journal. Missing or undecodable proof is
            // never interpreted as completed recovery.
            throw SyncStoreGenerationError.invalidManifest
        }

        if requiresActivationProof {
            // The atomic coordinator completed the only full materialization
            // replay and reconstructed the persisted ledger receipt before B.
            // The verified journal, immutable manifest and fsynced generation
            // are the durable activation proof after a crash. Repeating up to
            // 350k SwiftData rows plus 128 MiB of ledger synchronously during
            // app launch would add no publication safety and can trip the
            // watchdog. Keep relaunch validation structural and bounded.
            _ = try ShopSyncRecoveryLedger(
                generationStoreURL: storeURL,
                fileManager: fileManager,
                mode: .readExisting
            )
        }
        try validateActiveGenerationResourceBudget(storeURL: storeURL)
        try validateLiveGenerationStore(container: container)
        if isRecoveryFinalized, let recoveryFinalization {
            try restoreFinalizedMetadata(
                manifest: manifest,
                finalization: recoveryFinalization,
                container: container
            )
        }
        let active = SyncStoreActiveGeneration(
            container: container,
            manifest: manifest
        )
        cleanupAfterOpeningActiveStore(activeGenerationID: manifest.generationID)
        cleanupLegacyDefaultStoreAfterOpeningGeneration()
        return active
    }

    private func restoreFinalizedMetadata(
        manifest: SyncStoreGenerationManifest,
        finalization: SyncStoreRecoveryFinalization,
        container: ModelContainer
    ) throws {
        guard finalization.exactlyMatches(manifest),
              DeviceInstallIDStore.identityHash(
                for: try DeviceInstallIDStore(defaults: defaults)
                    .requireDeviceInstallID()
              ) == finalization.deviceIdentityHash,
              AccountBindingStore(defaults: defaults).restoreFinalizedGenerationMetadata(
                accountHash: finalization.accountHash,
                storeIdentity: finalization.storeIdentity,
                generationID: finalization.generationID,
                watermark: finalization.watermark,
                recoveryScope: manifest.checkpoint.scope,
                deviceIdentityHash: finalization.deviceIdentityHash,
                boundAt: manifest.activatedAt,
                materialCheckpoint: {
                    try WatermarkStore.MaterialCheckpoint.read(in: ModelContext(container), finalizedManifest: manifest)
                }
              ) else {
            throw SyncStoreGenerationError.defaultsConfigurationMismatch
        }
    }

    /// Opens only the named persisted stage. Never creates, resets, quarantines
    /// or publishes a generation while qualifying a legacy continuation.
    func existingStaging(scope: Task126VerifiedOwnerStoreScope, generationID: UUID,
        requiresAcceptedPrefix: Bool = true) throws -> SyncStoreGenerationHandle {
        lock.lock()
        defer { lock.unlock() }
        guard try decodeAndValidateManifestIfPresent()?.generationID != generationID else {
            throw SyncStoreGenerationError.invalidManifest
        }
        let relative = "generations/\(generationID.uuidString.lowercased())/store.store"
        let url = baseDirectory.appendingPathComponent(relative)
        let directory = url.deletingLastPathComponent()
        let directoryValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let fileValues = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        let progress = directory.appendingPathComponent("recovery-page-progress-v1.json")
        let progressExists = fileManager.fileExists(atPath: progress.path)
        let progressValues = progressExists ? try progress.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) : nil
        guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true,
              fileValues.isRegularFile == true, fileValues.isSymbolicLink != true,
              (!progressExists || (progressValues?.isRegularFile == true && progressValues?.isSymbolicLink != true)),
              !requiresAcceptedPrefix || progressExists,
              !fileManager.fileExists(atPath: directory.appendingPathComponent("quarantined").path),
              !requiresAcceptedPrefix || !fileManager.fileExists(atPath: directory.appendingPathComponent("recovery-page-prepared-v1.json").path) else {
            throw SyncStoreGenerationError.invalidManifest
        }
        let handle: SyncStoreGenerationHandle
        if let currentStaging, currentStaging.generationID == generationID {
            guard currentStaging.accountHash == scope.accountHash, currentStaging.shopID == scope.shopID,
                  currentStaging.storeIdentity == scope.storeIdentity,
                  currentStaging.deviceIdentityHash == scope.deviceIdentityHash else { throw SyncStoreGenerationError.invalidManifest }
            handle = currentStaging
        } else {
            guard currentStaging == nil else { throw SyncStoreGenerationError.stagingAlreadyOpen }
            handle = SyncStoreGenerationHandle(generationID: generationID, storeURL: url,
                relativeStorePath: relative, accountHash: scope.accountHash, shopID: scope.shopID,
                storeIdentity: scope.storeIdentity, deviceIdentityHash: scope.deviceIdentityHash,
                container: try SyncStoreSchema.makeFileBackedContainer(at: url))
        }
        try validateResourceBudget(for: handle)
        currentStaging = handle
        return handle
    }

    func prepareStaging(
        accountHash: String,
        shopID: UUID,
        storeIdentity: LocalStoreIdentity,
        deviceIdentityHash: String,
        resumeGenerationID: UUID? = nil
    ) throws -> SyncStoreGenerationHandle {
        lock.lock()
        defer { lock.unlock() }

        if let currentStaging {
            if try decodeAndValidateManifestIfPresent()?.generationID
                == currentStaging.generationID {
                // A prior activation crossed the durable pointer boundary but
                // failed during metadata/read-back work. Never hand that store
                // out as mutable staging again.
                self.currentStaging = nil
            } else if currentStaging.accountHash == accountHash,
                      currentStaging.shopID == shopID,
                      currentStaging.storeIdentity == storeIdentity,
                      currentStaging.deviceIdentityHash == deviceIdentityHash,
                      resumeGenerationID == nil || resumeGenerationID == currentStaging.generationID {
                return currentStaging
            } else {
                // Quarantine belongs to the captured scope. Release its
                // in-process handle so another authorized scope can stage
                // independently, while bounded directory retention keeps
                // the still-open store on disk until a safe relaunch.
                markCurrentStagingQuarantinedLocked(currentStaging)
                self.currentStaging = nil
            }
        }

        if let generationID = resumeGenerationID,
           try decodeAndValidateManifestIfPresent()?.generationID != generationID,
           fileManager.fileExists(atPath: generationsDirectory.appendingPathComponent(generationID.uuidString.lowercased())
             .appendingPathComponent("recovery-page-progress-v1.json").path),
           !fileManager.fileExists(atPath: generationsDirectory.appendingPathComponent(generationID.uuidString.lowercased())
             .appendingPathComponent("quarantined").path) {
            let relative = "generations/\(generationID.uuidString.lowercased())/store.store"
            let url = baseDirectory.appendingPathComponent(relative)
            let directory = url.deletingLastPathComponent()
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let fileValues = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            let progress = directory.appendingPathComponent("recovery-page-progress-v1.json")
            guard values.isDirectory == true, values.isSymbolicLink != true,
                  fileValues.isRegularFile == true, fileValues.isSymbolicLink != true,
                  !fileManager.fileExists(atPath: directory.appendingPathComponent("quarantined").path),
                  fileManager.fileExists(atPath: progress.path) else { throw SyncStoreGenerationError.invalidManifest }
            let handle = SyncStoreGenerationHandle(generationID: generationID, storeURL: url,
                relativeStorePath: relative, accountHash: accountHash, shopID: shopID,
                storeIdentity: storeIdentity, deviceIdentityHash: deviceIdentityHash,
                container: try SyncStoreSchema.makeFileBackedContainer(at: url))
            try validateResourceBudget(for: handle)
            currentStaging = handle
            return handle
        }

        // A generation that was active earlier in this process may still be
        // referenced by SwiftUI/SwiftData even after a successful swap, so it
        // must not be unlinked here. Keep disk growth bounded and require a
        // normal relaunch, where only the newly opened active generation can
        // be referenced, before creating additional staging stores.
        guard try retainedGenerationDirectoryCount()
            < Self.maximumRetainedGenerationDirectories else {
            throw SyncStoreGenerationError.cleanupRequiresRelaunch
        }
        let retainedBytes = try retainedGenerationAllocatedBytes()
        let (projectedBytes, projectedOverflow) = retainedBytes.addingReportingOverflow(
            ShopSyncRecoveryLimits.maximumGenerationDirectoryBytes
        )
        guard !projectedOverflow,
              projectedBytes <= ShopSyncRecoveryLimits.maximumRetainedGenerationBytes else {
            throw SyncStoreGenerationError.cleanupRequiresRelaunch
        }
        // Reserve enough headroom for the worst admitted staging generation,
        // not merely the final low-space stop. This prevents a recovery from
        // filling the volume halfway through a page stream.
        try validateAvailableRecoveryCapacity(
            requiredAdditionalBytes: ShopSyncRecoveryLimits.maximumGenerationDirectoryBytes
        )

        let generationID = UUID()
        let relativeStorePath = "generations/\(generationID.uuidString.lowercased())/store.store"
        let storeURL = baseDirectory.appendingPathComponent(relativeStorePath)
        try fileManager.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let handle = SyncStoreGenerationHandle(
            generationID: generationID,
            storeURL: storeURL,
            relativeStorePath: relativeStorePath,
            accountHash: accountHash,
            shopID: shopID,
            storeIdentity: storeIdentity,
            deviceIdentityHash: deviceIdentityHash,
            container: try SyncStoreSchema.makeFileBackedContainer(at: storeURL)
        )
        currentStaging = handle
        return handle
    }

    func observeLocalWorkBoundary(_ boundary: SyncStoreActivationBoundary) {
        activationBoundaryProbe(boundary)
    }

    func storeURLForLocalBodyReadback(_ manifest: SyncStoreGenerationManifest) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        // The active fence memo rereads and copies the full pointer bytes on
        // every access. Reuse its validated decoding, then check the live
        // generation directory and store path as before.
        guard try decodeActiveFenceManifestWithLockHeld() == manifest else {
            throw ShopSyncRecoveryContractError.checkpointChanged
        }
        return try resolvedStoreURL(for: manifest)
    }

    func captureActiveMutationFence(
        for active: SyncStoreActiveGeneration
    ) throws -> SyncStoreActiveMutationFence {
        lock.lock()
        defer { lock.unlock() }
        let currentManifest = try decodeActiveFenceManifestWithLockHeld()
        guard currentManifest == active.manifest else {
            throw ShopSyncRecoveryContractError.checkpointChanged
        }
        let files: [SyncStoreGenerationMutationFence.FileState]
        if let manifest = active.manifest {
            let handle = SyncStoreGenerationHandle(
                generationID: manifest.generationID,
                storeURL: try resolvedStoreURL(for: manifest),
                relativeStorePath: manifest.relativeStorePath,
                accountHash: manifest.accountHash,
                shopID: manifest.shopID,
                storeIdentity: manifest.storeIdentity,
                deviceIdentityHash: manifest.deviceIdentityHash,
                container: active.container
            )
            files = try mutationFenceForGeneration(handle).files
        } else {
            // The legacy source has no generation directory. Limit the
            // fence to its own SQLite family, never unrelated app files.
            let storeURL = legacyDefaultStoreURL ?? SyncStoreSchema.defaultStoreURL
            files = try ["", "-wal", "-shm"].compactMap { suffix in
                let fileURL = URL(fileURLWithPath: storeURL.path + suffix)
                guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
                return try mutationFileState(fileURL, relativePath: fileURL.lastPathComponent)
            }.sorted { $0.relativePath < $1.relativePath }
            guard !files.isEmpty else { throw SyncStoreGenerationError.activeStoreMissing }
        }
        return SyncStoreActiveMutationFence(presentationID: active.presentationID, files: files)
    }

    /// Optional optimization only. Failure must never replace full validation.
    /// Capture AFTER SwiftData has opened the store: WAL/SHM changes, migration,
    /// metadata changes and every unknown writer conservatively cause a miss.
    func capturePhysicalBodyProof(
        for active: SyncStoreActiveGeneration, fence: SyncStoreActiveMutationFence
    ) throws -> LocalCatalogPhysicalProofStore.Snapshot {
// TASK145_CAPTURE_FRONTIER_BEGIN capture-start
#if DEBUG
        enum CaptureFrontier: String {
            case manifest, initialFence, membership, storeURL, rootLayout
            case contextBefore, generationBudget, generationPath, generationDigest
            case finalFence, contextAfter, contextEquality, complete
        }
        var captureFrontier = CaptureFrontier.manifest
        var captureCompleted = false
        defer {
            if !captureCompleted {
                Logger(subsystem: "com.niwcyber.iOSMerchandiseControl", category: "LocalBodyQualification").notice("populated-qualification-physical kind.capture-failure frontier.\(captureFrontier.rawValue, privacy: .public)")
            }
        }
#endif
// TASK145_CAPTURE_FRONTIER_END capture-start
        guard let manifest = active.manifest else {
            throw LocalCatalogPhysicalProofStore.Failure.unavailable
        }
// TASK145_CAPTURE_FRONTIER_BEGIN initial-fence
#if DEBUG
        captureFrontier = .initialFence
#endif
// TASK145_CAPTURE_FRONTIER_END initial-fence
        guard try captureActiveMutationFence(for: active) == fence else {
            throw LocalCatalogPhysicalProofStore.Failure.unavailable
        }
// TASK145_CAPTURE_FRONTIER_BEGIN membership
#if DEBUG
        captureFrontier = .membership
#endif
// TASK145_CAPTURE_FRONTIER_END membership
        guard !fence.files.isEmpty, fence.files.count <= 32 else {
            throw LocalCatalogPhysicalProofStore.Failure.unavailable
        }
// TASK145_CAPTURE_FRONTIER_BEGIN store-url
#if DEBUG
        captureFrontier = .storeURL
#endif
// TASK145_CAPTURE_FRONTIER_END store-url
        let directory = try storeURLForLocalBodyReadback(manifest).deletingLastPathComponent()
// TASK145_CAPTURE_FRONTIER_BEGIN rootLayout
#if DEBUG
        captureFrontier = .rootLayout
#endif
// TASK145_CAPTURE_FRONTIER_END rootLayout
        for root in [directory, generationsDirectory, baseDirectory] {
            guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw LocalCatalogPhysicalProofStore.Failure.unavailable
            }
        }
// TASK145_CAPTURE_FRONTIER_BEGIN contextBefore
#if DEBUG
        captureFrontier = .contextBefore
#endif
// TASK145_CAPTURE_FRONTIER_END contextBefore
        let context = try physicalBodyProofContext(for: active, manifest: manifest)
        var files: [LocalCatalogPhysicalProofStore.File] = []
        var total = 0
        for state in fence.files {
// TASK145_CAPTURE_FRONTIER_BEGIN generationBudget
#if DEBUG
            captureFrontier = .generationBudget
#endif
// TASK145_CAPTURE_FRONTIER_END generationBudget
            let (next, overflow) = total.addingReportingOverflow(state.fileSize)
            guard !overflow, next <= ShopSyncRecoveryLimits.maximumGenerationDirectoryBytes else {
                throw LocalCatalogPhysicalProofStore.Failure.unavailable
            }
            total = next
// TASK145_CAPTURE_FRONTIER_BEGIN generationPath
#if DEBUG
            captureFrontier = .generationPath
#endif
// TASK145_CAPTURE_FRONTIER_END generationPath
            let url = directory.appendingPathComponent(state.relativePath).standardizedFileURL
            guard url.path.hasPrefix(directory.standardizedFileURL.path + "/") else {
                throw LocalCatalogPhysicalProofStore.Failure.unavailable
            }
// TASK145_CAPTURE_FRONTIER_BEGIN generationDigest
#if DEBUG
            captureFrontier = .generationDigest
#endif
// TASK145_CAPTURE_FRONTIER_END generationDigest
            files.append(try LocalCatalogPhysicalProofStore.fileDigest(url, expected: state))
        }
// TASK145_CAPTURE_FRONTIER_BEGIN final-fence
#if DEBUG
        captureFrontier = .finalFence
#endif
// TASK145_CAPTURE_FRONTIER_END final-fence
        guard try captureActiveMutationFence(for: active) == fence else {
            throw LocalCatalogPhysicalProofStore.Failure.unavailable
        }
// TASK145_CAPTURE_FRONTIER_BEGIN context-after
#if DEBUG
        captureFrontier = .contextAfter
#endif
// TASK145_CAPTURE_FRONTIER_END context-after
        let finalContext = try physicalBodyProofContext(for: active, manifest: manifest)
// TASK145_CAPTURE_FRONTIER_BEGIN context-equality
#if DEBUG
        captureFrontier = .contextEquality
#endif
// TASK145_CAPTURE_FRONTIER_END context-equality
        guard finalContext == context else {
            throw LocalCatalogPhysicalProofStore.Failure.unavailable
        }
// TASK145_CAPTURE_FRONTIER_BEGIN complete
#if DEBUG
        captureFrontier = .complete
        captureCompleted = true
#endif
// TASK145_CAPTURE_FRONTIER_END complete
        return .init(version: LocalCatalogPhysicalProofStore.version,
            keyAccount: LocalCatalogPhysicalProofStore.keyAccount(baseDirectory: baseDirectory,
                deviceIdentityHash: manifest.deviceIdentityHash),
            generationID: manifest.generationID, contextSHA256: LocalCatalogPhysicalProofStore.hash(context), files: files)
    }

    var physicalBodyProofURL: URL {
        // Never included in the generation's own digest or used as authority.
        baseDirectory.appendingPathComponent("local-body-physical-proof-v1.json")
    }

    func reusesPhysicalBodyProof(_ snapshot: LocalCatalogPhysicalProofStore.Snapshot) -> Bool {
        LocalCatalogPhysicalProofStore.matches(snapshot, capsuleURL: physicalBodyProofURL)
    }

    func physicalBodyProofReuseToken(_ snapshot: LocalCatalogPhysicalProofStore.Snapshot) -> LocalCatalogPhysicalProofStore.ReuseToken? {
        LocalCatalogPhysicalProofStore.reuseToken(snapshot, capsuleURL: physicalBodyProofURL)
    }

    /// Called under the existing active-store writer lease. The same bounded
    /// control file represents either dirty or a validated, sealed snapshot.
    func invalidatePhysicalBodyProof(for manifest: SyncStoreGenerationManifest) throws {
        lock.lock()
        defer { lock.unlock() }
        guard try decodeAndValidateManifestIfPresent() == manifest else {
            throw SyncStoreGenerationError.invalidManifest
        }
        try LocalCatalogPhysicalProofStore.markDirty(generationID: manifest.generationID,
                                                     capsuleURL: physicalBodyProofURL)
    }

    /// Called only AFTER full validation and the ORIGINAL current publication.
    /// A failed optional seal leaves the accepted RAM proof intact.
    func sealPhysicalBodyProof(_ snapshot: LocalCatalogPhysicalProofStore.Snapshot,
                              for active: SyncStoreActiveGeneration,
                              fence: SyncStoreActiveMutationFence) -> Bool {
// TASK145_PHYSICAL_FRONTIER_BEGIN seal-recapture
#if DEBUG
        var sealFrontier = "recapture", sealCompleted = false, sealThrew = false
        defer {
            Logger(subsystem: "com.niwcyber.iOSMerchandiseControl", category: "LocalBodyQualification").notice("populated-qualification-physical kind.seal frontier.\(sealFrontier, privacy: .public) completed.\(sealCompleted, privacy: .public) threw.\(sealThrew, privacy: .public)")
        }
#endif
// TASK145_PHYSICAL_FRONTIER_END seal-recapture
        do {
            guard try capturePhysicalBodyProof(for: active, fence: fence) == snapshot else { return false }
// TASK145_PHYSICAL_FRONTIER_BEGIN seal-persist
#if DEBUG
            sealFrontier = "persist"
#endif
// TASK145_PHYSICAL_FRONTIER_END seal-persist
            try LocalCatalogPhysicalProofStore.seal(snapshot, capsuleURL: physicalBodyProofURL)
// TASK145_PHYSICAL_FRONTIER_BEGIN seal-success
#if DEBUG
            sealFrontier = "success"; sealCompleted = true
#endif
// TASK145_PHYSICAL_FRONTIER_END seal-success
            return true
        } catch {
// TASK145_PHYSICAL_FRONTIER_BEGIN seal-catch
#if DEBUG
            sealThrew = true
#endif
// TASK145_PHYSICAL_FRONTIER_END seal-catch
            return false
        }
    }

    private func physicalBodyProofContext(
        for active: SyncStoreActiveGeneration, manifest: SyncStoreGenerationManifest
    ) throws -> Data {
        let binding = AccountBindingStore(defaults: defaults)
        let shops = SelectedShopStore(defaults: defaults)
        // Capture every live source of the historical context before considering
        // encoding reuse. In particular selection refresh timestamps remain in
        // the byte identity even though the authority projection omits them.
        let bindingData = PhysicalProofContextInput.owned(binding.currentBindingData)
        let selectedShopData = PhysicalProofContextInput.owned(
            shops.selectedShopData(accountHash: manifest.accountHash))
        let activeAccount = defaults.string(forKey: "mobile.shopContext.activeAccountHash.v1").map { Data($0.utf8) }
        let pendingJournal = binding.hasPendingReplacementJournal
        let denied = shops.hasConfirmedDeviceDenial(accountHash: manifest.accountHash,
            shopID: manifest.shopID, deviceIdentityHash: manifest.deviceIdentityHash)
        var files: [Data?] = []
        for url in [manifestURL, recoveryJournalURL, recoveryFinalizationURL] {
            // Missing versus empty is distinct. Permission/layout/read errors
            // cannot be converted into an absent journal or finalization.
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue else { throw LocalCatalogPhysicalProofStore.Failure.unavailable }
                files.append(try LocalCatalogPhysicalProofStore.readData(url, maximumBytes: 512 * 1_024))
            } else {
                let parent = url.deletingLastPathComponent()
                guard try fileManager.contentsOfDirectory(atPath: parent.path).contains(url.lastPathComponent) == false else {
                    throw LocalCatalogPhysicalProofStore.Failure.unavailable
                }
                files.append(nil)
            }
        }
        return try active.encodedContextForPhysicalProof(.init(bindingData: bindingData,
            selectedShopData: selectedShopData, activeAccountUTF8: activeAccount,
            hasPendingReplacementJournal: pendingJournal, confirmedDeviceDenial: denied, files: files))
    }

    func activate(
        _ staging: SyncStoreGenerationHandle,
        mutationFence: SyncStoreGenerationMutationFence,
        checkpointBeforeDownload: ShopSyncRecoveryCheckpoint,
        checkpoint: ShopSyncRecoveryCheckpoint,
        localVerification: ShopSyncRecoveryLocalVerificationReceipt,
        baselineRunID: UUID,
        journal: AccountRecoveryJournalSnapshot,
        activatedAt: Date = Date()
    ) throws -> SyncStoreActiveGeneration {
        lock.lock()
        defer { lock.unlock() }

        guard let currentStaging,
              currentStaging.generationID == staging.generationID else {
            throw SyncStoreGenerationError.stagingAlreadyOpen
        }
        guard fileManager.fileExists(atPath: staging.storeURL.path) else {
            throw SyncStoreGenerationError.stagingStoreMissing
        }
        try validateResourceBudget(for: staging)
        guard Self.isVerifiedRecoveryPublication(
                checkpointBeforeDownload: checkpointBeforeDownload,
                checkpoint: checkpoint
              ),
              checkpoint.shopId == staging.shopID,
              checkpoint.integrity.totalViolationCount == 0,
              journal.replacement.accountHash == staging.accountHash,
              journal.replacement.storeIdentity == staging.storeIdentity,
              journal.deviceIdentityHash == staging.deviceIdentityHash,
              journal.generationID == staging.generationID,
              journal.phase == .verified,
              journal.checkpointDigest == checkpoint.checkpointDigest,
              journal.watermark == checkpoint.maxEventID,
              journal.baselineRunID == baselineRunID,
              localVerification.matches(checkpoint),
              mutationFence.generationID == staging.generationID else {
            throw SyncStoreGenerationError.stagingScopeChanged
        }
        guard mutationFence == (try mutationFenceForGeneration(staging)) else {
            throw SyncStoreGenerationError.stagingChangedAfterVerification
        }
        let manifest = SyncStoreGenerationManifest(
            generationID: staging.generationID,
            relativeStorePath: staging.relativeStorePath,
            accountHash: staging.accountHash,
            shopID: staging.shopID,
            storeIdentity: staging.storeIdentity,
            deviceIdentityHash: staging.deviceIdentityHash,
            recoveryMode: journal.mode,
            checkpointBeforeDownload: checkpointBeforeDownload,
            checkpoint: checkpoint,
            localVerification: localVerification,
            baselineRunID: baselineRunID,
            activatedAt: activatedAt
        )
        let encoded = try Self.encoder.encode(manifest)
        guard encoded.count <= ShopSyncRecoveryLimits.maximumGenerationManifestBytes else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        let previousManifestData = fileManager.fileExists(atPath: manifestURL.path)
            ? try boundedData(
                at: manifestURL,
                maximumBytes: ShopSyncRecoveryLimits.maximumGenerationManifestBytes
              )
            : nil
        // Flush the complete SQLite family and its parent directory before
        // publishing the generation pointer. A crash before the pointer rename
        // leaves G-old selected; a crash after it leaves durable G-new bytes,
        // including a non-empty WAL when SwiftData has one open.
        try synchronizeGenerationForActivation(staging)
        activationBoundaryProbe(.beforeManifestRename)
        do {
            try encoded.write(to: manifestURL, options: [.atomic])
            activationBoundaryProbe(.afterManifestRename)
            try synchronizeFile(manifestURL)
            try synchronizeDirectory(baseDirectory)
            // Once the atomic pointer has named this generation, it may never
            // be returned by prepareStaging/resetStaging, even if a later
            // read-back or UserDefaults repair fails.
            try activationDurabilityProbe()
            let readBack = try decodeAndValidateManifest()
            guard readBack == manifest else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
        } catch {
            // This generation crossed the publication boundary. Even when we
            // successfully restore G-old below, G-new must never be handed
            // back as mutable staging: its SQLite family and ledger may have
            // been observed as active before the post-rename probe failed.
            markCurrentStagingQuarantinedLocked(staging)
            self.currentStaging = nil
            // Restore the previously verified pointer (or the legacy-default
            // absence of a pointer) before surfacing the failed activation.
            if let previousManifestData {
                try previousManifestData.write(to: manifestURL, options: [.atomic])
                try synchronizeFile(manifestURL)
            } else if fileManager.fileExists(atPath: manifestURL.path) {
                try fileManager.removeItem(at: manifestURL)
            }
            try synchronizeDirectory(baseDirectory)
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        self.currentStaging = nil
        return SyncStoreActiveGeneration(container: staging.container, manifest: manifest)
    }

    func activeManifest() throws -> SyncStoreGenerationManifest? {
        guard fileManager.fileExists(atPath: manifestURL.path) else { return nil }
        return try decodeAndValidateManifest()
    }

    func markRecoveryFinalized(_ manifest: SyncStoreGenerationManifest) throws {
        lock.lock()
        defer { lock.unlock() }
        guard try decodeAndValidateManifest() == manifest else {
            throw SyncStoreGenerationError.invalidManifest
        }
        let finalization = try SyncStoreRecoveryFinalization(manifest: manifest)
        let encoded = try Self.encoder.encode(finalization)
        guard encoded.count <= ShopSyncRecoveryLimits.maximumGenerationManifestBytes else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        try encoded.write(to: recoveryFinalizationURL, options: [.atomic])
        try synchronizeFile(recoveryFinalizationURL)
        try synchronizeDirectory(baseDirectory)
        guard try decodeRecoveryFinalizationIfPresent() == finalization else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
    }

    func isRecoveryFinalized(_ manifest: SyncStoreGenerationManifest) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard try decodeAndValidateManifest() == manifest else { return false }
        return try decodeRecoveryFinalizationIfPresent()?.exactlyMatches(manifest) == true
    }

    func markStagingQuarantined(_ staging: SyncStoreGenerationHandle) {
        lock.lock()
        defer { lock.unlock() }
        guard currentStaging?.generationID == staging.generationID else { return }
        guard (try? decodeAndValidateManifestIfPresent()?.generationID)
            != staging.generationID else {
            currentStaging = nil
            return
        }
        markCurrentStagingQuarantinedLocked(staging)
        // Do not reuse a partially downloaded generation. The container may
        // still be referenced in this process, so physical deletion remains a
        // bounded next-launch operation.
        currentStaging = nil
    }

    private func markCurrentStagingQuarantinedLocked(_ staging: SyncStoreGenerationHandle) {
        let marker = staging.storeURL.deletingLastPathComponent()
            .appendingPathComponent("quarantined", isDirectory: false)
        try? Data().write(to: marker, options: [.atomic])
    }

    func resetStaging(_ staging: SyncStoreGenerationHandle) throws {
        lock.lock()
        defer { lock.unlock() }
        guard currentStaging?.generationID == staging.generationID else {
            throw SyncStoreGenerationError.stagingAlreadyOpen
        }
        guard try decodeAndValidateManifestIfPresent()?.generationID
            != staging.generationID else {
            currentStaging = nil
            throw SyncStoreGenerationError.stagingAlreadyOpen
        }
        try deleteAll(ProductPrice.self, from: staging.container)
        try deleteAll(Product.self, from: staging.container)
        try deleteAll(HistoryEntry.self, from: staging.container)
        try deleteAll(LocalPendingChange.self, from: staging.container)
        try deleteAll(SyncEventOutboxEntry.self, from: staging.container)
        try deleteAll(SupabaseCatalogBaselineRecord.self, from: staging.container)
        try deleteAll(Supplier.self, from: staging.container)
        try deleteAll(ProductCategory.self, from: staging.container)
        try deleteAll(SupabaseCatalogBaselineRun.self, from: staging.container)
        try validateResourceBudget(for: staging)
    }

    func validateResourceBudget(for staging: SyncStoreGenerationHandle) throws {
        let generationDirectory = staging.storeURL.deletingLastPathComponent().standardizedFileURL
        guard generationDirectory.deletingLastPathComponent()
                == generationsDirectory.standardizedFileURL,
              try allocatedBytes(in: generationDirectory)
                <= ShopSyncRecoveryLimits.maximumGenerationDirectoryBytes else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        try validateAvailableRecoveryCapacity()
    }

    func captureMutationFence(
        for staging: SyncStoreGenerationHandle
    ) throws -> SyncStoreGenerationMutationFence {
        lock.lock()
        defer { lock.unlock() }
        guard currentStaging?.generationID == staging.generationID else {
            throw SyncStoreGenerationError.stagingAlreadyOpen
        }
        try validateResourceBudget(for: staging)
        return try mutationFenceForGeneration(staging)
    }

    /// Proves that no file belonging to the staged generation changed across
    /// an asynchronous recovery boundary.  The active generation is never
    /// consulted here: a failed proof keeps it selected and causes the caller
    /// to discard this staging directory instead of publishing a partial one.
    func validateMutationFence(
        _ expected: SyncStoreGenerationMutationFence,
        for staging: SyncStoreGenerationHandle
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard currentStaging?.generationID == staging.generationID,
              expected.generationID == staging.generationID else {
            throw SyncStoreGenerationError.stagingAlreadyOpen
        }
        try validateResourceBudget(for: staging)
        guard expected == (try mutationFenceForGeneration(staging)) else {
            throw SyncStoreGenerationError.stagingChangedAfterVerification
        }
    }

    private func cleanupAfterOpeningActiveStore(activeGenerationID: UUID) {
        bestEffortCleanup(excluding: activeGenerationID)
    }

    private func cleanupAfterOpeningDefaultStore() {
        bestEffortCleanup(excluding: nil)
    }

    private func retainedGenerationDirectoryCount() throws -> Int {
        try generationDirectories().count
    }

    private func retainedGenerationAllocatedBytes() throws -> Int {
        var total = 0
        for directory in try generationDirectories() {
            let bytes = try allocatedBytes(in: directory)
            let (next, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow,
                  next <= ShopSyncRecoveryLimits.maximumRetainedGenerationBytes else {
                throw SyncStoreGenerationError.cleanupRequiresRelaunch
            }
            total = next
        }
        return total
    }

    private func allocatedBytes(in directory: URL) throws -> Int {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .fileAllocatedSizeKey
            ],
            options: []
        ) else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        var total = 0
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(
                forKeys: [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .fileAllocatedSizeKey
                ]
            )
            guard values.isSymbolicLink != true else {
                throw SyncStoreGenerationError.generationResourceBudgetExceeded
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                throw SyncStoreGenerationError.generationResourceBudgetExceeded
            }
            let bytes = max(values.fileSize ?? 0, values.fileAllocatedSize ?? 0)
            let (next, overflow) = total.addingReportingOverflow(bytes)
            guard bytes >= 0, !overflow else {
                throw SyncStoreGenerationError.generationResourceBudgetExceeded
            }
            total = next
        }
        return total
    }

    private func validateActiveGenerationResourceBudget(storeURL: URL) throws {
        let directory = storeURL.deletingLastPathComponent().standardizedFileURL
        guard directory.deletingLastPathComponent() == generationsDirectory.standardizedFileURL,
              try allocatedBytes(in: directory)
                <= ShopSyncRecoveryLimits.maximumGenerationDirectoryBytes else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
    }

    private func mutationFenceForGeneration(
        _ staging: SyncStoreGenerationHandle
    ) throws -> SyncStoreGenerationMutationFence {
        let directory = staging.storeURL.deletingLastPathComponent().standardizedFileURL
        guard directory.deletingLastPathComponent() == generationsDirectory.standardizedFileURL,
              let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .fileAllocatedSizeKey,
                    .contentModificationDateKey
                ],
                options: []
              ) else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        let prefix = directory.path + "/"
        var files: [SyncStoreGenerationMutationFence.FileState] = []
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .fileAllocatedSizeKey,
                .contentModificationDateKey
            ])
            guard values.isSymbolicLink != true else {
                throw SyncStoreGenerationError.generationResourceBudgetExceeded
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true,
                  fileURL.standardizedFileURL.path.hasPrefix(prefix),
                  let fileSize = values.fileSize,
                  let modificationDate = values.contentModificationDate,
                  fileSize >= 0 else {
                throw SyncStoreGenerationError.generationResourceBudgetExceeded
            }
            _ = modificationDate
            files.append(try mutationFileState(fileURL,
                relativePath: String(fileURL.standardizedFileURL.path.dropFirst(prefix.count))))
            guard files.count <= 32 else {
                throw SyncStoreGenerationError.generationResourceBudgetExceeded
            }
        }
        return SyncStoreGenerationMutationFence(
            generationID: staging.generationID,
            files: files.sorted { $0.relativePath < $1.relativePath }
        )
    }

    private func mutationFileState(
        _ fileURL: URL, relativePath: String
    ) throws -> SyncStoreGenerationMutationFence.FileState {
        let values = try fileURL.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            .fileAllocatedSizeKey, .contentModificationDateKey
        ])
        guard values.isSymbolicLink != true, values.isRegularFile == true,
              let size = values.fileSize, size >= 0,
              let modified = values.contentModificationDate else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        #if canImport(Darwin)
        // Preserve the Foundation size, allocation and modification-time
        // representations used in durable proofs. Read the inode and verify
        // the current file type and size without allocating a full attributes dictionary.
        var metadata = stat()
        let status = fileURL.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &metadata) } ?? -1
        }
        guard status == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_size == size else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        let inode = metadata.st_ino
        #else
        let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
        guard let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        #endif
        return .init(relativePath: relativePath, fileSize: size,
            allocatedSize: max(size, values.fileAllocatedSize ?? 0),
            modificationTimeBits: modified.timeIntervalSinceReferenceDate.bitPattern,
            systemFileNumber: inode)
    }

    private func validateAvailableRecoveryCapacity(
        requiredAdditionalBytes: Int = 0
    ) throws {
        let values = try baseDirectory.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ]
        )
        let available = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
        guard let available else {
            throw SyncStoreGenerationError.insufficientRecoveryDiskCapacity
        }
        let (required, overflow) = Int64(
            ShopSyncRecoveryLimits.minimumAvailableCapacityForRecovery
        ).addingReportingOverflow(Int64(requiredAdditionalBytes))
        if overflow || available < required {
            throw SyncStoreGenerationError.insufficientRecoveryDiskCapacity
        }
    }

    private func synchronizeGenerationForActivation(
        _ staging: SyncStoreGenerationHandle
    ) throws {
        let storeCandidates = [
            staging.storeURL,
            URL(fileURLWithPath: staging.storeURL.path + "-wal"),
            URL(fileURLWithPath: staging.storeURL.path + "-shm")
        ]
        for candidate in storeCandidates where fileManager.fileExists(atPath: candidate.path) {
            try synchronizeFile(candidate)
        }
        let generationDirectory = staging.storeURL.deletingLastPathComponent()
        let ledgerDirectory = generationDirectory
            .appendingPathComponent("recovery-ledger-v1", isDirectory: true)
        if fileManager.fileExists(atPath: ledgerDirectory.path) {
            for domain in ShopSyncRecoveryDomain.allCases {
                let ledgerURL = ledgerDirectory
                    .appendingPathComponent("\(domain.rawValue).ndjson", isDirectory: false)
                if fileManager.fileExists(atPath: ledgerURL.path) {
                    try synchronizeFile(ledgerURL)
                }
            }
            try synchronizeDirectory(ledgerDirectory)
        }
        try synchronizeDirectory(generationDirectory)
        // Persist the generation directory entry itself before publishing the
        // manifest pointer from the sibling base directory. Without this parent
        // fsync, a power loss could retain the pointer but lose G-new's name.
        try synchronizeDirectory(generationsDirectory)
    }

    private func synchronizeFile(_ url: URL) throws {
        #if canImport(Darwin)
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        defer { _ = Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        #else
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.synchronize()
        #endif
    }

    private func synchronizeDirectory(_ url: URL) throws {
        #if canImport(Darwin)
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        defer { _ = Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        #endif
    }

    private func generationDirectories() throws -> [URL] {
        try fileManager.contentsOfDirectory(
            at: generationsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        .filter { directory in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func bestEffortCleanup(excluding activeGenerationID: UUID?) {
        // Cleanup must never make a verified active store unavailable. Each
        // launch performs a small, idempotent amount of work; a retained-count
        // guard in prepareStaging prevents unbounded growth if deletion keeps
        // failing or many legacy directories already exist.
        guard let directories = try? generationDirectories() else { return }
        let bindingStore = AccountBindingStore(defaults: defaults)
        let journal = bindingStore.pendingRecoveryJournal
        let resumableGeneration: UUID? = {
            guard let journal, journal.phase == .staging || journal.phase == .verified,
                  let generation = journal.generationID,
                  journal.replacement.accountHash == bindingStore.currentBinding?.accountHash,
                  journal.replacement.storeIdentity == bindingStore.currentBinding?.storeIdentity,
                  let shop = SelectedShopStore(defaults: defaults).selectedShop(accountHash: journal.replacement.accountHash),
                  shop.localStoreIdentity == journal.replacement.storeIdentity,
                  let device = try? DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID(),
                  DeviceInstallIDStore.identityHash(for: device) == journal.deviceIdentityHash else { return nil }
            let directory = generationsDirectory.appendingPathComponent(generation.uuidString.lowercased())
            guard fileManager.fileExists(atPath: directory.appendingPathComponent("recovery-page-progress-v1.json").path),
                  !fileManager.fileExists(atPath: directory.appendingPathComponent("quarantined").path) else { return nil }
            return generation
        }()
        var deletionAttempts = 0
        for directory in directories {
            guard deletionAttempts < Self.maximumCleanupDeletionsPerLaunch else { return }
            let generation = UUID(uuidString: directory.lastPathComponent)
            guard generation != activeGenerationID, generation != resumableGeneration else { continue }
            deletionAttempts += 1
            GenerationStoreFiles.shared.removeIfClosed(at: directory.appendingPathComponent("store.store")) {
                try? fileManager.removeItem(at: directory)
            }
        }
    }

    private func cleanupLegacyDefaultStoreAfterOpeningGeneration() {
        guard let legacyDefaultStoreURL else { return }
        // This runs only after a verified generation manifest and its SQLite
        // store have both opened successfully in a fresh process. The legacy
        // default store is therefore no longer an active fallback. Remove the
        // bounded SQLite family idempotently; never touch arbitrary siblings.
        let candidates = [
            legacyDefaultStoreURL,
            URL(fileURLWithPath: legacyDefaultStoreURL.path + "-shm"),
            URL(fileURLWithPath: legacyDefaultStoreURL.path + "-wal")
        ]
        GenerationStoreFiles.shared.removeIfClosed(at: legacyDefaultStoreURL) {
            for candidate in candidates where fileManager.fileExists(atPath: candidate.path) {
                try? fileManager.removeItem(at: candidate)
            }
        }
    }

    private func decodeAndValidateManifest() throws -> SyncStoreGenerationManifest {
        do {
            let data = try boundedData(
                at: manifestURL,
                maximumBytes: ShopSyncRecoveryLimits.maximumGenerationManifestBytes
            )
            return try decodeAndValidateManifest(data)
        } catch let error as SyncStoreGenerationError {
            throw error
        } catch {
            throw SyncStoreGenerationError.invalidManifest
        }
    }

    private func decodeAndValidateManifest(_ data: Data) throws -> SyncStoreGenerationManifest {
        let manifest = try Self.decoder.decode(SyncStoreGenerationManifest.self, from: data)
        guard manifest.schemaVersion == SyncStoreGenerationManifest.currentSchemaVersion,
              manifest.relativeStorePath == "generations/\(manifest.generationID.uuidString.lowercased())/store.store",
              manifest.accountHash.count == 64,
              manifest.deviceIdentityHash.count == 64,
              Self.isVerifiedRecoveryPublication(
                checkpointBeforeDownload: manifest.checkpointBeforeDownload,
                checkpoint: manifest.checkpoint
              ),
              manifest.checkpoint.shopId == manifest.shopID,
              manifest.checkpoint.maxEventID != nil,
              manifest.localVerification.matches(manifest.checkpoint) else {
            throw SyncStoreGenerationError.invalidManifest
        }
        _ = try resolvedStoreURL(for: manifest)
        return manifest
    }

    private func decodeActiveFenceManifestWithLockHeld() throws -> SyncStoreGenerationManifest? {
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            activeFenceManifestReadback = nil
            return nil
        }
        do {
            let live = try boundedData(at: manifestURL, maximumBytes: ShopSyncRecoveryLimits.maximumGenerationManifestBytes)
            // boundedData may map a file. Copy before decoding/comparing so
            // an in-place replacement can never mutate the cached byte identity.
            let bytes = live.withUnsafeBytes { buffer -> Data in
                guard let address = buffer.baseAddress else { return Data() }
                return Data(bytes: address, count: buffer.count)
            }
            if let readback = activeFenceManifestReadback, readback.bytes == bytes {
                return readback.manifest
            }
            let manifest = try decodeAndValidateManifest(bytes)
            activeFenceManifestReadback = (bytes, manifest)
            return manifest
        } catch let error as SyncStoreGenerationError {
            activeFenceManifestReadback = nil
            throw error
        } catch {
            activeFenceManifestReadback = nil
            throw SyncStoreGenerationError.invalidManifest
        }
    }

    /// A generation may be downloaded behind checkpoint A and then proven
    /// against checkpoint B after its fenced tail is validated.  Requiring
    /// A==B here made a real, fully verified snapshot look like no work under
    /// concurrent writes.  Publication remains fail-closed: scope/shop must
    /// stay exact, B may only advance monotonically, and the caller supplies
    /// a receipt that matches B before the manifest pointer is written.
    private static func isVerifiedRecoveryPublication(
        checkpointBeforeDownload: ShopSyncRecoveryCheckpoint,
        checkpoint: ShopSyncRecoveryCheckpoint
    ) -> Bool {
        guard checkpointBeforeDownload.schemaVersion == checkpoint.schemaVersion,
              checkpointBeforeDownload.status == "ready",
              checkpoint.status == "ready",
              checkpointBeforeDownload.shopId == checkpoint.shopId,
              checkpointBeforeDownload.scope == checkpoint.scope,
              let beforeID = checkpointBeforeDownload.maxEventID,
              let verifiedID = checkpoint.maxEventID,
              verifiedID >= beforeID,
              let beforeCatalog = try? ShopSyncRecoveryCanonical.eventID(
                checkpointBeforeDownload.syncEvents.domainMaxIds.catalog
              ),
              let verifiedCatalog = try? ShopSyncRecoveryCanonical.eventID(
                checkpoint.syncEvents.domainMaxIds.catalog
              ),
              let beforePrices = try? ShopSyncRecoveryCanonical.eventID(
                checkpointBeforeDownload.syncEvents.domainMaxIds.prices
              ),
              let verifiedPrices = try? ShopSyncRecoveryCanonical.eventID(
                checkpoint.syncEvents.domainMaxIds.prices
              ),
              let beforeHistory = try? ShopSyncRecoveryCanonical.eventID(
                checkpointBeforeDownload.syncEvents.domainMaxIds.history
              ),
              let verifiedHistory = try? ShopSyncRecoveryCanonical.eventID(
                checkpoint.syncEvents.domainMaxIds.history
              ),
              verifiedCatalog >= beforeCatalog,
              verifiedPrices >= beforePrices,
              verifiedHistory >= beforeHistory else {
            return false
        }
        return true
    }

    private func decodeAndValidateManifestIfPresent() throws -> SyncStoreGenerationManifest? {
        guard fileManager.fileExists(atPath: manifestURL.path) else { return nil }
        return try decodeAndValidateManifest()
    }

    private func decodeRecoveryFinalizationIfPresent() throws -> SyncStoreRecoveryFinalization? {
        guard fileManager.fileExists(atPath: recoveryFinalizationURL.path) else { return nil }
        do {
            let data = try boundedData(
                at: recoveryFinalizationURL,
                maximumBytes: ShopSyncRecoveryLimits.maximumGenerationManifestBytes
            )
            let finalization = try Self.decoder.decode(
                SyncStoreRecoveryFinalization.self,
                from: data
            )
            guard finalization.schemaVersion == SyncStoreRecoveryFinalization.currentSchemaVersion,
                  finalization.accountHash.count == 64,
                  finalization.deviceIdentityHash.count == 64,
                  finalization.checkpointDigest.count == 64,
                  finalization.watermark >= 0 else {
                throw SyncStoreGenerationError.invalidManifest
            }
            return finalization
        } catch let error as SyncStoreGenerationError {
            throw error
        } catch {
            throw SyncStoreGenerationError.invalidManifest
        }
    }

    private func boundedData(at url: URL, maximumBytes: Int) throws -> Data {
        // The live fence reads this manifest on every authority check. Query
        // only the attributes needed to admit a bounded regular file.
        let currentURL = URL(fileURLWithPath: url.path, isDirectory: false)
        let values = try currentURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size >= 0, size <= maximumBytes else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        let data = try Data(contentsOf: currentURL, options: [.mappedIfSafe])
        guard data.count == size else {
            throw SyncStoreGenerationError.generationResourceBudgetExceeded
        }
        return data
    }

    private func resolvedStoreURL(for manifest: SyncStoreGenerationManifest) throws -> URL {
        let resolved = baseDirectory
            .appendingPathComponent(manifest.relativeStorePath)
            .standardizedFileURL
        let expectedParent = baseDirectory.standardizedFileURL.path + "/"
        guard resolved.path.hasPrefix(expectedParent),
              resolved.deletingLastPathComponent().lastPathComponent
                == manifest.generationID.uuidString.lowercased() else {
            throw SyncStoreGenerationError.invalidManifest
        }
        return resolved
    }

    /// A committed generation is intentionally mutable after its recovery
    /// journal is cleared. Relaunch therefore validates the pointer, schema and
    /// the ability to read every table, but never compares live counts/outbox
    /// against the historical activation checkpoint.
    private func validateLiveGenerationStore(container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        do {
            try probe(Product.self, context: context)
            try probe(Supplier.self, context: context)
            try probe(ProductCategory.self, context: context)
            try probe(ProductPrice.self, context: context)
            try probe(HistoryEntry.self, context: context)
            try probe(LocalPendingChange.self, context: context)
            try probe(SyncEventOutboxEntry.self, context: context)
            try probe(SupabaseCatalogBaselineRun.self, context: context)
            try probe(SupabaseCatalogBaselineRecord.self, context: context)
        } catch {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
    }

    private func probe<Model: PersistentModel>(
        _: Model.Type,
        context: ModelContext
    ) throws {
        var descriptor = FetchDescriptor<Model>()
        descriptor.fetchLimit = 1
        _ = try context.fetch(descriptor)
    }

    private static func journal(
        _ journal: AccountRecoveryJournalSnapshot,
        exactlyMatches manifest: SyncStoreGenerationManifest
    ) -> Bool {
        journal.replacement.accountHash == manifest.accountHash
            && journal.replacement.storeIdentity == manifest.storeIdentity
            && journal.deviceIdentityHash == manifest.deviceIdentityHash
            && journal.mode == manifest.recoveryMode
            && journal.generationID == manifest.generationID
            && journal.checkpointDigest == manifest.checkpoint.checkpointDigest
            && journal.watermark == manifest.checkpoint.maxEventID
            && journal.baselineRunID == manifest.baselineRunID
            && manifest.checkpoint.shopId == manifest.shopID
    }

    private func deleteAll<Model: PersistentModel>(
        _: Model.Type,
        from container: ModelContainer,
        batchSize: Int = 256
    ) throws {
        while true {
            let context = ModelContext(container)
            context.autosaveEnabled = false
            var descriptor = FetchDescriptor<Model>()
            descriptor.fetchLimit = max(1, batchSize)
            let rows = try context.fetch(descriptor)
            guard !rows.isEmpty else { return }
            try context.transaction {
                for row in rows { context.delete(row) }
                try context.save()
            }
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

private nonisolated struct LocalBodyQualificationReadbackFailure: Error, Sendable {
    let stage: String // Only fixed literals assigned by the existing worker.
    let underlying: any Error
    let performedFullValidation: Bool
    init(stage: String, underlying: any Error, performedFullValidation: Bool = false) {
        self.stage = stage; self.underlying = underlying
        self.performedFullValidation = performedFullValidation
    }
}

private nonisolated struct LocalBodyQualificationReadback: Sendable {
    let fence: SyncStoreActiveMutationFence
    let reusableSnapshot: LocalCatalogPhysicalProofStore.Snapshot?
    let verifiedSnapshot: LocalCatalogPhysicalProofStore.Snapshot?
    let reuseToken: LocalCatalogPhysicalProofStore.ReuseToken?
    var reusedPhysicalProof: Bool { reuseToken != nil }
}

@MainActor
final class SyncStoreGenerationController: ObservableObject, @unchecked Sendable {
    private static let qualificationLogger = Logger(
        subsystem: "com.niwcyber.iOSMerchandiseControl", category: "LocalBodyQualification"
    )

    private static func qualificationErrorReason(_ error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let failure = error as? SyncStoreGenerationError {
            switch failure {
            case .activationReadBackFailed: return "activation-readback-failed"
            case .invalidManifest: return "invalid-manifest"
            case .activeStoreMissing: return "active-store-missing"
            case .generationResourceBudgetExceeded: return "resource-budget"
            default: return "unknown"
            }
        }
        if let failure = error as? ShopSyncRecoveryContractError {
            switch failure {
            case .checkpointChanged: return "checkpoint-changed"
            case .persistedLedgerInvalid: return "persisted-ledger-invalid"
            case .resourceBudgetExceeded, .totalResourceBudgetExceeded: return "resource-budget"
            default: return "unknown"
            }
        }
        return "unknown"
    }

    @Published private(set) var active: SyncStoreActiveGeneration
    @Published private(set) var loadFailureCode: String?
    @Published private(set) var localBodyQualificationRevision = 0

    // Only the foreground session can attest a live local identity. Neither a
    // stored owner ID nor a provisional read publication is a writer grant.
    var authenticatedLocalOwner: (@MainActor () -> UUID?)?
    private(set) var sameScopeRecoveryHostPublication: SyncSameScopeRecoveryHostPublication?
    private let repository: SyncStoreGenerationRepository?
    private let defaults: UserDefaults
    private var presentationBoundaryObserver: ((String) -> Void)?
    private var localBodyQualificationTask: Task<Bool, Never>?
    private var cachedReadPublication: Task126CachedReadPublication?
    private var durableQualificationRefreshTask: Task<Void, Never>?
    private var manifestQualificationID: UUID?
    private var manifestQualificationRequested = false
    private var manifestQualificationOwner: UUID?
    private var manifestQualificationStartedOwner: UUID?
    private var manifestQualificationLaunch: (id: UUID, started: Bool, drainsPredecessor: Bool)?
    #if DEBUG
    private var rootQualificationObservationTicket: UInt64 = 0
    private var qualificationRetiredForTesting = false
    // Tests hold the real detached readback before its existing publication guards.
    var localBodyQualificationBeforePublicationForTesting: (@MainActor () async -> Void)? {
        didSet {
            if localBodyQualificationBeforePublicationForTesting != nil, revokeCachedReadPublication() {
                localBodyQualificationRevision &+= 1
            }
        }
    }
    var localBodyQualificationDidEnterForTesting: (@MainActor () -> Void)?
    var localBodyQualificationBeforeDomainForTesting: (@MainActor @Sendable (Task126LocalReadDomain) async throws -> Void)? {
        didSet {
            if localBodyQualificationBeforeDomainForTesting != nil, revokeCachedReadPublication() {
                localBodyQualificationRevision &+= 1
            }
        }
    }
    private(set) var localBodyFullReadbackCountForTesting = 0
    private(set) var localBodyPhysicalReuseCountForTesting = 0
    private(set) var localBodyPhysicalSealCountForTesting = 0
    #endif
    private struct EmptyRootProof {
        let scope: Task126VerifiedOwnerStoreScope
        let container: ModelContainer
        let fence: SyncStoreActiveMutationFence
    }
    private var emptyRootProof: EmptyRootProof?
    private var emptyPublicationSuccessorBudget = 0

    private var displayedRootFence: LocalModelGenerationFence?

    /// The environment reference is stable until the displayed physical
    /// container changes. Retained old views still evaluate the live fence.
    var rootGenerationFence: LocalModelGenerationFence {
        if let displayedRootFence, displayedRootFence.matches(controller: self, displayedContainer: modelContainer) {
            return displayedRootFence
        }
        let next = LocalModelGenerationFence(controller: self, displayedContainer: modelContainer)
        displayedRootFence = next
        return next
    }

    private var displayedBusinessAccess: LocalBusinessAccessGate?

    func rootBusinessAccessGate(fence: LocalModelGenerationFence, displayedContainer: ModelContainer,
                                authViewModel: SupabaseAuthViewModel,
                                authorizationState: LocalAuthorizationRevisionState,
                                shopContext: ShopContext) -> LocalBusinessAccessGate {
        let revision = LocalBusinessAccessGate.Revision(ownerUserID: authViewModel.localMutationOwnerUserID,
            authorizationRevision: authorizationState.revision, bodyQualificationRevision: localBodyQualificationRevision,
            scopeLeaseGeneration: Task126OwnerStoreGate.localBodyProofAdmissionGeneration(),
            manifest: activeManifest, shopContext: shopContext)
        if let displayedBusinessAccess, displayedBusinessAccess.matches(fence: fence, controller: self,
            displayedContainer: displayedContainer, authViewModel: authViewModel,
            authorizationState: authorizationState, revision: revision) {
            return displayedBusinessAccess
        }
        let next = LocalBusinessAccessGate(fence: fence, controller: self, displayedContainer: displayedContainer,
            authViewModel: authViewModel, authorizationState: authorizationState, revision: revision)
        if fence.admits(controller: self, displayedContainer: displayedContainer) { displayedBusinessAccess = next }
        return next
    }

    var modelContainer: ModelContainer { active.container }
    var activeManifest: SyncStoreGenerationManifest? { active.manifest }
    var presentationID: String { active.presentationID }

    func setPresentationBoundaryObserver(_ observer: @escaping (String) -> Void) {
        presentationBoundaryObserver = observer
    }

    func captureLease(for container: ModelContainer) -> SyncStoreGenerationLease? {
        guard active.container === container else { return nil }
        return SyncStoreGenerationLease(
            presentationID: active.presentationID,
            containerIdentity: ObjectIdentifier(active.container)
        )
    }

    func validateLease(_ lease: SyncStoreGenerationLease) throws {
        guard lease.presentationID == active.presentationID,
              lease.containerIdentity == ObjectIdentifier(active.container) else {
            throw SyncStoreGenerationError.staleGenerationLease
        }
    }

    // The isolated DEBUG opening retains its existing repository load/catch.
    // Normal startup uses the preloaded adoption path and has no fallback container.
    private init(recoveringRepository repository: SyncStoreGenerationRepository?, defaults: UserDefaults) {
        self.defaults = defaults
        self.repository = repository
        do {
            guard let repository else { throw SyncStoreGenerationError.unavailable }
            #if DEBUG
            Task145StoreLoadFailureObservation.record(.repositoryLoad)
            #endif
            let loaded = try repository.loadActive()
            self.active = loaded
            self.loadFailureCode = nil
            Task126OwnerStoreGate.registerActiveGenerationContainer(loaded.container, manifest: loaded.manifest)
            startLocalBodyQualification()
        } catch {
            let fallback = SyncStoreActiveGeneration(
                container: try! SyncStoreSchema.makeInMemoryContainer(),
                manifest: nil
            )
            self.active = fallback
            self.loadFailureCode = "sync_store_generation_load_failed"
            Task126OwnerStoreGate.registerActiveGenerationContainer(fallback.container)
            #if DEBUG
            Task145StoreLoadFailureObservation.record(error as? SyncStoreGenerationError == .invalidManifest
                ? .invalidManifestCaught : .otherLoadFailureCaught)
            #endif
        }
    }

    #if DEBUG
    static func openingControlledRepositoryForTesting(
        _ repository: SyncStoreGenerationRepository, runID: UUID, defaults: UserDefaults = .standard
    ) throws -> SyncStoreGenerationController {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TASK145_SAFE_STORE_FAILURE_UI"] == "malformed-manifest",
              environment["TASK144_LOCAL_AVAILABILITY_FIXTURE"].flatMap(UUID.init(uuidString:)) == runID,
              repository.defaults === defaults,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw SyncStoreGenerationError.defaultsConfigurationMismatch
        }
        let expected = support.appendingPathComponent("task144-root-fixtures", isDirectory: true)
            .appendingPathComponent(runID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("generation-root", isDirectory: true)
            .standardizedFileURL
        guard repository.baseDirectory.standardizedFileURL == expected,
              repository.baseDirectory.resolvingSymlinksInPath() == expected.resolvingSymlinksInPath(),
              repository.manifestURL.standardizedFileURL == expected.appendingPathComponent("active-generation.json"),
              try Data(contentsOf: repository.manifestURL) == Task145StoreLoadFailureObservation.malformedManifest else {
            throw SyncStoreGenerationError.invalidManifest
        }
        return SyncStoreGenerationController(recoveringRepository: repository, defaults: defaults)
    }
    #endif

    init(
        repository: SyncStoreGenerationRepository,
        defaults: UserDefaults = .standard,
        startInitialQualification: Bool = true
    ) throws {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache" {
            NSLog("TASK146_B2_COST39 phase.controller-init-entry uptime_ns.%llu", DispatchTime.now().uptimeNanoseconds)
        }
        #endif
        guard repository.defaults === defaults else {
            throw SyncStoreGenerationError.defaultsConfigurationMismatch
        }
        self.defaults = defaults
        self.repository = repository
        let loaded = try repository.loadActive()
        #if DEBUG
        if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache" {
            NSLog("TASK146_B2_COST39 phase.controller-load-return uptime_ns.%llu", DispatchTime.now().uptimeNanoseconds)
        }
        #endif
        self.active = loaded
        self.loadFailureCode = nil
        Task126OwnerStoreGate.registerActiveGenerationContainer(loaded.container, manifest: loaded.manifest)
        if startInitialQualification { startLocalBodyQualification() }
        #if DEBUG
        if ProcessInfo.processInfo.environment["TASK146_B2_DOMAIN_UI"] == "cache" {
            NSLog("TASK146_B2_COST39 phase.controller-init-return uptime_ns.%llu", DispatchTime.now().uptimeNanoseconds)
        }
        #endif
    }

    /// Adopts the exact container already opened by the one physical bootstrap worker.
    /// Explicit synchronous repository/test initializers above remain unchanged.
    init(adopting opened: SyncStoreOpenedGeneration) throws {
        let (repository, loaded, defaults) = try opened.claimForAdoption()
        self.defaults = defaults
        self.repository = repository
        self.active = loaded
        self.loadFailureCode = nil
        Task126OwnerStoreGate.registerActiveGenerationContainer(loaded.container, manifest: loaded.manifest)
    }

    /// Once the opener has shared the container with its launch observer,
    /// qualify with no owner only if that observer has not started an owned
    /// qualification. An ownerless request would otherwise retire its worker.
    func startInitialLocalBodyQualificationIfIdle() {
        guard localBodyQualificationTask == nil else { return }
        startLocalBodyQualification()
    }

    static func ephemeral() -> SyncStoreGenerationController {
        SyncStoreGenerationController(
            ephemeralContainer: try! SyncStoreSchema.makeInMemoryContainer()
        )
    }

    private init(ephemeralContainer: ModelContainer) {
        self.defaults = .standard
        self.repository = nil
        self.active = SyncStoreActiveGeneration(container: ephemeralContainer, manifest: nil)
        self.loadFailureCode = nil
        Task126OwnerStoreGate.registerActiveGenerationContainer(ephemeralContainer)
    }

    /// A genuine shop-context event may arrive before the current readback
    /// finishes. Coalesce it into one successor instead of cancelling/restarting
    /// a scan on every render, or losing readiness while the root stays hidden.
    func requestLocalBodyQualificationAfterShopContextChange(ownerUserID: UUID) {
        guard active.manifest != nil,
              !Task126OwnerStoreGate.hasCurrentLocalBodyProof(active.container) else { return }
        manifestQualificationOwner = ownerUserID
        if manifestQualificationID != nil {
            manifestQualificationRequested = true
        } else {
            startLocalBodyQualification(ownerUserID: ownerUserID)
        }
    }

    @discardableResult
    private func revokeCachedReadPublication() -> Bool {
        let withdrewProof = cachedReadPublication?.revoke() ?? false
        cachedReadPublication = nil
        return withdrewProof
    }

    #if DEBUG
    /// Test fixtures can outlive a controller after a real reopen. Preserve
    /// only the worker handles still outstanding at its deinitialization.
    var onQualificationReleaseForTesting: (@MainActor (Task<Bool, Never>?, Task<Void, Never>?) -> Void)?
    #endif

    isolated deinit {
        cachedReadPublication?.revoke()
        #if DEBUG
        onQualificationReleaseForTesting?(localBodyQualificationTask, durableQualificationRefreshTask)
        #endif
    }

    private func finishManifestQualification(_ identity: UUID, published: Bool, cancelled: Bool) {
        guard manifestQualificationID == identity else { return }
        revokeCachedReadPublication()
        manifestQualificationID = nil
        manifestQualificationStartedOwner = nil
        localBodyQualificationRevision &+= 1
        let retry = manifestQualificationRequested && !published && !cancelled
        let owner = manifestQualificationOwner
        manifestQualificationRequested = false
        if retry, let owner {
            startLocalBodyQualification(ownerUserID: owner)
        }
    }

    /// A publication and a later physical invalidation can coalesce into one
    /// hidden render. Only an actual fresh invalidation consumes this request.
    func requestEmptyRootQualificationAfterPublication(ownerUserID: UUID) {
        guard emptyPublicationSuccessorBudget > 0, localBodyQualificationRevision > 0,
              active.manifest == nil, let repository, let proof = emptyRootProof,
              proof.scope.ownerUserID == ownerUserID, active.container === proof.container,
              permitsEmptyQualificationReadback(scope: proof.scope, captured: active),
              let currentFence = try? repository.captureActiveMutationFence(for: active),
              currentFence != proof.fence else { return }
        // A successor does not reset the budget of its initiating lifecycle
        // request. Duplicate notifications cannot create an unbounded chain.
        emptyPublicationSuccessorBudget -= 1
        startEmptyRootQualification(ownerUserID: ownerUserID, repository: repository)
    }

    /// Full current catalog readback is deliberately outside MainActor. The
    /// result cannot authorize another scope, changed file or newer generation.
    private var preferredLocalReadDomain: Task126LocalReadDomain = .catalog

    func preferLocalReadDomain(_ domain: Task126LocalReadDomain) {
        preferredLocalReadDomain = domain
    }

    private func scheduleDurableQualificationRefresh(generationID: UUID, ownerUserID: UUID?) {
        #if DEBUG
        guard !qualificationRetiredForTesting else { return }
        #endif
        guard active.manifest?.generationID == generationID else { return }
        durableQualificationRefreshTask?.cancel()
        durableQualificationRefreshTask = Task { [weak self] in
            // Wait for the last local/ACK commit in a short burst. If the
            // process exits first, the durable dirty marker forces a miss.
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            if self?.manifestQualificationID != nil, let running = self?.localBodyQualificationTask {
                _ = await running.value
            }
            guard let self, !Task.isCancelled, self.active.manifest?.generationID == generationID,
                  self.manifestQualificationID == nil else { return }
            self.startLocalBodyQualification(ownerUserID: ownerUserID, refreshingDurableProof: true)
        }
    }

    func startLocalBodyQualification(ownerUserID: UUID? = nil, refreshingDurableProof: Bool = false,
                                     allowsCachedStartupRead: Bool = false) {
        #if DEBUG
        guard !qualificationRetiredForTesting else { return }
        #endif
        guard let repository else {
            #if DEBUG
            Task144RootObservation.record("body-start", "branch.repository-absent", callsite: "SyncStoreGeneration.startLocalBodyQualification")
            #endif
            return
        }
        guard let manifest = active.manifest else {
            emptyPublicationSuccessorBudget = 1
            #if DEBUG
            Task144RootObservation.record("body-start", "branch.empty-root-dispatch", callsite: "SyncStoreGeneration.startLocalBodyQualification")
            #endif
            startEmptyRootQualification(ownerUserID: ownerUserID, repository: repository)
            return
        }
        emptyRootProof = nil
        let hasCurrentBodyProof = Task126OwnerStoreGate.hasCurrentLocalBodyProof(active.container)
        let needsDurableRefresh = refreshingDurableProof &&
            LocalCatalogPhysicalProofStore.isDirty(generationID: manifest.generationID, capsuleURL: repository.physicalBodyProofURL)
        guard !hasCurrentBodyProof || needsDurableRefresh else {
            #if DEBUG
            Task144RootObservation.record("body-start", "branch.manifest-body-already-proven", callsite: "SyncStoreGeneration.startLocalBodyQualification")
            #endif
            return
        }
        // Phase/presentation events do not revoke a current owner's scan.
        // Keep its physical readback alive and coalesce one successor request.
        // A real owner change still follows the cancellation path below.
        if manifestQualificationID != nil, manifestQualificationStartedOwner == ownerUserID {
            manifestQualificationRequested = true
            manifestQualificationOwner = ownerUserID
            return
        }
        #if DEBUG
        Task144RootObservation.record("body-start", "branch.manifest-body-qualification", callsite: "SyncStoreGeneration.startLocalBodyQualification")
        #endif
        let retiringQualification = localBodyQualificationTask
        // Only a still-queued populated task has no worker to drain. An empty
        // root task, started task or queued task draining an older predecessor
        // retains the original join (including owner -> nil -> new owner).
        let retiringQualificationNotStarted = manifestQualificationLaunch.map {
            $0.id == manifestQualificationID && !$0.started && !$0.drainsPredecessor
        } ?? false
        let withdrewCachedReads = revokeCachedReadPublication()
        retiringQualification?.cancel()
        let captured = active
        let container = captured.container
        if !hasCurrentBodyProof {
            Task126OwnerStoreGate.configureLocalBodyFence(container: container, proven: false,
                invalidateDurableProof: { [weak repository] in
                    guard let repository else { throw SyncStoreGenerationError.unavailable }
                    try repository.invalidatePhysicalBodyProof(for: manifest)
                },
                didCommit: { [weak self] owner in
                    // This maintenance job outlives the writer invocation. Do
                    // not inherit its TaskLocal scope or dispatch callbacks.
                    Task.detached { @MainActor [weak self] in
                        self?.scheduleDurableQualificationRefresh(generationID: manifest.generationID, ownerUserID: owner)
                    }
                },
                provider: { [weak container, weak repository] in
                    guard let container, let repository else { return nil }
                    return try? repository.captureActiveMutationFence(for: .init(container: container, manifest: manifest))
                })
        }
        let bindingStore = AccountBindingStore(defaults: defaults)
        let expectedBinding = bindingStore.currentBinding
        let expectedJournal = bindingStore.pendingRecoveryJournal
        let expectedPendingJournal = bindingStore.hasPendingReplacementJournal
        let selectedStore = SelectedShopStore(defaults: defaults)
        let expectedShop = selectedStore.selectedShop(accountHash: manifest.accountHash)
        let selectionStamp = selectedStore.readSelectionStamp(accountHash: manifest.accountHash)
        let authorizationRevision = selectedStore.localAuthorizationRevision
        let liveOwner = authenticatedLocalOwner?()
        let device = try? DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID()
        let identity = UUID()
        manifestQualificationID = identity
        manifestQualificationLaunch = (identity, false, retiringQualification != nil && !retiringQualificationNotStarted)
        manifestQualificationStartedOwner = ownerUserID
        manifestQualificationRequested = false
        manifestQualificationOwner = ownerUserID
        #if DEBUG
        if Task144RootObservation.enabled { rootQualificationObservationTicket &+= 1 }
        let earlyMemoPublicationAllowed = localBodyQualificationBeforePublicationForTesting == nil
            && localBodyQualificationBeforeDomainForTesting == nil
        #else
        let earlyMemoPublicationAllowed = true
        #endif
        // The worker can admit only local read capabilities, tied to this
        // attempt and the existing lease. The complete writer proof stays on
        // the original MainActor publication path.
        let earlyMemoPublication: Task126CachedReadPublication?
        if allowsCachedStartupRead, !hasCurrentBodyProof, earlyMemoPublicationAllowed, let ownerUserID {
            earlyMemoPublication = Task126CachedReadPublication(ownerUserID: ownerUserID, defaults: defaults,
                admissionGeneration: Task126OwnerStoreGate.localBodyProofAdmissionGeneration())
        } else {
            earlyMemoPublication = nil
        }
        cachedReadPublication = earlyMemoPublication
        // Initial local reads depend on this qualification. Preserve the caller's
        // priority for maintenance of a store whose body proof is already current.
        let foregroundQualificationPriority: TaskPriority? = hasCurrentBodyProof ? nil : .userInitiated
// TASK145_COST39_BEGIN qualification-start
#if DEBUG
        let qualificationCostStartNS = DispatchTime.now().uptimeNanoseconds
#endif
// TASK145_COST39_END qualification-start
        let operation: @MainActor @Sendable () async -> Bool = { [weak self] in
            if self?.manifestQualificationLaunch?.id == identity {
                self?.manifestQualificationLaunch?.started = true
            }
            #if DEBUG
            self?.localBodyQualificationDidEnterForTesting?()
            #endif
// TASK145_COST39_BEGIN qualification-attempts
#if DEBUG
            var qualificationCostAttempts: UInt64 = 0
#endif
// TASK145_COST39_END qualification-attempts
            var published = false
            var firstFailureStage = "none"
            var firstFailureReason = "none"
            var firstPublicationFailure = "none"
            var authorityClosureEntered = false
            var authorityClosurePassed = false
            var reusedPhysicalProof = false
            var sealedPhysicalProof = false
            func noteFailure(_ stage: String, _ reason: String) {
                if firstFailureStage == "none" { firstFailureStage = stage; firstFailureReason = reason }
            }
            func observeAuthority(_ value: Bool, _ reason: String) -> Bool {
                if !value && firstPublicationFailure == "none" { firstPublicationFailure = reason }
                return value
            }
            func observeOptional<T>(_ value: T?, _ reason: String) -> T? {
                _ = observeAuthority(value != nil, reason)
                return value
            }
            defer {
                let ownerPresent = ownerUserID != nil
                let ownerMatches = ownerUserID.map(AccountBindingStore.accountHash(for:)) == manifest.accountHash
                let bindingMatches = expectedBinding?.accountHash == manifest.accountHash
                    && expectedBinding?.storeIdentity == manifest.storeIdentity
                let shopMatches = expectedShop?.shopID == manifest.shopID
                    && expectedShop?.localStoreIdentity == manifest.storeIdentity
                let currentTask = self?.manifestQualificationID == identity
                let currentContainer = self?.active.container === container
                let currentManifest = self?.active.manifest == manifest
                SyncStoreGenerationController.qualificationLogger.notice("populated-qualification published.\(published, privacy: .public) cancelled.\(Task.isCancelled, privacy: .public) first-stage.\(firstFailureStage, privacy: .public) first-reason.\(firstFailureReason, privacy: .public) first-publication.\(firstPublicationFailure, privacy: .public) authority-entered.\(authorityClosureEntered, privacy: .public) authority-passed.\(authorityClosurePassed, privacy: .public) owner-argument-present.\(ownerPresent, privacy: .public) owner-argument-matches.\(ownerMatches, privacy: .public) captured-binding-matches.\(bindingMatches, privacy: .public) captured-shop-matches.\(shopMatches, privacy: .public) captured-pending-journal.\(expectedPendingJournal, privacy: .public) captured-journal-present.\(expectedJournal != nil, privacy: .public) task-current.\(currentTask, privacy: .public) container-current.\(currentContainer, privacy: .public) manifest-current.\(currentManifest, privacy: .public) sdk-owner.NOT_OBSERVED physical-reused.\(reusedPhysicalProof, privacy: .public) physical-sealed.\(sealedPhysicalProof, privacy: .public)")
// TASK145_COST39_BEGIN qualification-terminal
#if DEBUG
                let elapsed = DispatchTime.now().uptimeNanoseconds &- qualificationCostStartNS
                SyncStoreGenerationController.qualificationLogger.notice("populated-qualification-cost kind.qualification start_ns.\(qualificationCostStartNS, privacy: .public) elapsed_ns.\(elapsed, privacy: .public) attempts.\(qualificationCostAttempts, privacy: .public) cancelled.\(Task.isCancelled, privacy: .public)")
#endif
// TASK145_COST39_END qualification-terminal
                earlyMemoPublication?.revoke()
                self?.finishManifestQualification(identity, published: published, cancelled: Task.isCancelled)
            }
            // Publish the new owner's task immediately, but wait for the old
            // worker to terminate before starting another validation.
            if let retiringQualification, !retiringQualificationNotStarted { _ = await retiringQualification.value }
            #if DEBUG
            // This fixture observes the one qualification carrying real owner authority.
            if ownerUserID == nil, self?.localBodyQualificationBeforeDomainForTesting != nil { return false }
            #endif
            for _ in 0..<2 {
                guard !Task.isCancelled else { noteFailure("capture-before", "cancelled"); return false }
                // A synchronous observer can replace an immediate launch before
                // its handle is assigned. Its identity must still be current
                // before it submits any physical worker.
                guard self?.manifestQualificationID == identity else {
                    noteFailure("capture-before", "qualification-replaced"); return false
                }
// TASK145_COST39_BEGIN worker-attempt-ordinal
#if DEBUG
                qualificationCostAttempts &+= 1
                let qualificationCostAttempt = qualificationCostAttempts
#endif
// TASK145_COST39_END worker-attempt-ordinal
                let work = Task.detached(priority: foregroundQualificationPriority ?? .utility) { [weak self] in
                    var stage = "capture-before"
                    var performedFullValidation = false
// TASK145_COST39_BEGIN worker-start
#if DEBUG
                    let workerCostStartNS = DispatchTime.now().uptimeNanoseconds
                    var workerCostReturnedNormally = false
                    defer {
                        let elapsed = DispatchTime.now().uptimeNanoseconds &- workerCostStartNS
                        Logger(subsystem: "com.niwcyber.iOSMerchandiseControl", category: "LocalBodyQualification").notice("populated-qualification-cost kind.worker start_ns.\(workerCostStartNS, privacy: .public) elapsed_ns.\(elapsed, privacy: .public) attempt.\(qualificationCostAttempt, privacy: .public) returned.\(workerCostReturnedNormally, privacy: .public) cancelled.\(Task.isCancelled, privacy: .public) last_stage.\(stage, privacy: .public)")
                    }
#endif
// TASK145_COST39_END worker-start
                    do {
                        try Task.checkCancellation()
                        let before = try repository.captureActiveMutationFence(for: captured)
                        // Optimization failures are misses, never swallowed body errors.
                        let physicalBefore = try? repository.capturePhysicalBodyProof(for: captured, fence: before)
                        let reuseToken = physicalBefore.flatMap(repository.physicalBodyProofReuseToken)
                        let reused = reuseToken != nil
                        if !reused {
                            stage = "body-validation"
                            performedFullValidation = true
                            let storeURL = try repository.storeURLForLocalBodyReadback(manifest)
                            var pending: Set<Task126LocalReadDomain> = [.catalog, .sessions, .priceHistory]
                            var rejected: Set<Task126LocalReadDomain> = []
                            // La lettura usa un ModelContext indipendente e il registro in sola lettura.
                            // La prova dei prezzi si pubblica solo dopo catalogo e sessioni, con gli
                            // stessi vincoli di generazione e autorizzazione. Il figlio termina qui
                            // anche in caso di annullamento della verifica o di rifiuto del catalogo.
                            async let priceRead: Void = {
                                if earlyMemoPublicationAllowed {
                                    try Task.checkCancellation()
                                    try LocalCatalogBodyProofStore.validate(container: container, manifest: manifest,
                                        storeURL: storeURL, domain: .priceHistory)
                                }
                            }()
                            while !pending.isEmpty {
                                try Task.checkCancellation()
                                let preferred = await MainActor.run { [weak self] in self?.preferredLocalReadDomain ?? .catalog }
                                // Price history depends on catalog. It must not
                                // delay the independent sessions publication.
                                let domain: Task126LocalReadDomain
                                if preferred != .priceHistory, pending.contains(preferred) { domain = preferred }
                                else if pending.contains(.catalog) { domain = .catalog }
                                else if pending.contains(.sessions) { domain = .sessions }
                                else { domain = .priceHistory }
                                pending.remove(domain)
                                if domain == .priceHistory, rejected.contains(.catalog), !earlyMemoPublicationAllowed { continue }
                                #if DEBUG
                                try await self?.localBodyQualificationBeforeDomainForTesting?(domain)
                                #endif
                                do {
                                    if domain == .priceHistory && earlyMemoPublicationAllowed {
                                        try await priceRead
                                        if rejected.contains(.catalog) { continue }
                                    } else {
                                        try LocalCatalogBodyProofStore.validate(container: container, manifest: manifest,
                                            storeURL: storeURL, domain: domain)
                                    }
                                } catch SyncStoreGenerationError.activationReadBackFailed {
                                    rejected.insert(domain)
                                    continue
                                } catch {
                                    // An unclassified storage failure is not a
                                    // proven isolated data mismatch.
                                    await MainActor.run { [weak self] in
                                        guard let self, self.manifestQualificationID == identity else { return }
                                        Task126OwnerStoreGate.clearLocalReadProofs(container)
                                        self.localBodyQualificationRevision &+= 1
                                    }
                                    throw error
                                }
                                guard try repository.captureActiveMutationFence(for: captured) == before else {
                                    throw ShopSyncRecoveryContractError.checkpointChanged
                                }
                                await MainActor.run { [weak self] in
                                    guard let self, !Task.isCancelled, self.manifestQualificationID == identity,
                                          self.active.container === container, self.active.manifest == manifest else { return }
                                    #if DEBUG
                                    // The controlled qualification hold covers every read capability.
                                    // These tests publish only through the existing awaited boundary below.
                                    guard self.localBodyQualificationBeforePublicationForTesting == nil else { return }
                                    #endif
                                    guard Task126OwnerStoreGate.acceptCurrentLocalReadProof(container: container, domain: domain,
                                            ownerUserID: ownerUserID, defaults: self.defaults,
                                            fence: before) else { return }
                                    self.localBodyQualificationRevision &+= 1
                                }
                            }
                            guard rejected.isEmpty else { throw SyncStoreGenerationError.activationReadBackFailed }
                        }
                        stage = "capture-after"
                        #if DEBUG
                        var probe = B2QualificationTimingProbe("worker-after-reuse", active: reused)
                        #endif
                        let after = try repository.captureActiveMutationFence(for: captured)
                        #if DEBUG
                        probe.mark("fence-after")
                        #endif
                        guard before == after else { throw ShopSyncRecoveryContractError.checkpointChanged }
                        var physicalAfter: LocalCatalogPhysicalProofStore.Snapshot?
                        if physicalBefore != nil {
                            physicalAfter = try? repository.capturePhysicalBodyProof(for: captured, fence: after)
                        }
                        #if DEBUG
                        probe.mark("snapshot-after")
                        #endif
                        if reused, physicalBefore != physicalAfter {
                            throw ShopSyncRecoveryContractError.checkpointChanged
                        }
                        if let earlyMemoPublication, earlyMemoPublication.isCurrent,
                           let reuseToken, let verified = physicalAfter {
                            // Both complete authenticated snapshots agreed. Check
                            // the latest protected binding and physical bytes a
                            // final time under the same current read lease.
                            // Contention or a revoked permit simply leaves the
                            // original MainActor publication to decide admission.
                            let accepted = LocalCatalogPhysicalProofStore.withLatestBinding(reuseToken) {
                                #if DEBUG
                                probe.mark("protected-binding-ready")
                                #endif
                                let admitted = Task126OwnerStoreGate.acceptCachedLocalReadProofs(container: container, manifest: manifest,
                                    publication: earlyMemoPublication, fence: after) {
                                    #if DEBUG
                                    probe.mark("lease-validation-entry")
                                    #endif
                                    let snapshotMatches = (try? repository.capturePhysicalBodyProof(for: captured, fence: after)) == verified
                                    #if DEBUG
                                    probe.mark("snapshot-under-lease")
                                    #endif
                                    guard snapshotMatches else { return false }
                                    let capsuleMatches = LocalCatalogPhysicalProofStore.capsuleStillMatches(reuseToken,
                                        capsuleURL: repository.physicalBodyProofURL)
                                    #if DEBUG
                                    probe.mark("capsule-under-lease")
                                    #endif
                                    return capsuleMatches
                                }
                                #if DEBUG
                                probe.mark("lease-return")
                                #endif
                                return admitted
                            }
                            #if DEBUG
                            probe.mark("publication-return")
                            #endif
                            #if DEBUG
                            if accepted { Task144RootObservation.recordCachedCatalogRowStage("memo-read-authority") }
                            #else
                            _ = accepted
                            #endif
                        }
                        let sealCandidate = !reused && physicalBefore == physicalAfter ? physicalAfter : nil
                        #if DEBUG
                        probe.mark("eligibility")
                        probe.emit()
                        #endif
// TASK145_PHYSICAL_FRONTIER_BEGIN eligibility
#if DEBUG
                        var contextSame = -1, identitySame = -1, membershipSame = -1
                        var metadataChangedKinds = -1, digestChangedKinds = -1
                        if let earlier = physicalBefore, let later = physicalAfter {
                            contextSame = earlier.contextSHA256 == later.contextSHA256 ? 1 : 0
                            identitySame = earlier.version == later.version && earlier.keyAccount == later.keyAccount
                                && earlier.generationID == later.generationID ? 1 : 0
                            membershipSame = earlier.files.map { $0.state.relativePath }
                                == later.files.map { $0.state.relativePath } ? 1 : 0
                            if membershipSame == 1 {
                                metadataChangedKinds = 0; digestChangedKinds = 0
                                for pair in zip(earlier.files, later.files) {
                                    let path = pair.0.state.relativePath
                                    let kind: Int
                                    if path.hasSuffix("-wal") { kind = 2 }
                                    else if path.hasSuffix("-shm") { kind = 4 }
                                    else if path.hasPrefix("recovery-ledger-v1/") { kind = 8 }
                                    else if path == "store.store" { kind = 1 }
                                    else { kind = 16 }
                                    if pair.0.state != pair.1.state || pair.0.deviceID != pair.1.deviceID
                                        || pair.0.changeTimeSeconds != pair.1.changeTimeSeconds
                                        || pair.0.changeTimeNanoseconds != pair.1.changeTimeNanoseconds {
                                        metadataChangedKinds |= kind
                                    }
                                    if pair.0.sha256 != pair.1.sha256 { digestChangedKinds |= kind }
                                }
                            }
                        }
                        // Only already-computed snapshots; -1 means unavailable, masks use
                        // main=1/WAL=2/SHM=4/ledger=8/other=16. No paths or hashes are logged.
                        Logger(subsystem: "com.niwcyber.iOSMerchandiseControl", category: "LocalBodyQualification").notice("populated-qualification-physical kind.eligibility before_present.\(physicalBefore != nil, privacy: .public) after_present.\(physicalAfter != nil, privacy: .public) reused.\(reused, privacy: .public) candidate_present.\(sealCandidate != nil, privacy: .public) context_same.\(contextSame, privacy: .public) identity_same.\(identitySame, privacy: .public) membership_same.\(membershipSame, privacy: .public) metadata_changed_kinds.\(metadataChangedKinds, privacy: .public) digest_changed_kinds.\(digestChangedKinds, privacy: .public)")
#endif
// TASK145_PHYSICAL_FRONTIER_END eligibility
// TASK145_COST39_BEGIN worker-returned
#if DEBUG
                        workerCostReturnedNormally = true
#endif
// TASK145_COST39_END worker-returned
                        return LocalBodyQualificationReadback(fence: after,
                            reusableSnapshot: sealCandidate, verifiedSnapshot: physicalAfter, reuseToken: reuseToken)
                    } catch {
                        throw LocalBodyQualificationReadbackFailure(stage: stage, underlying: error,
                            performedFullValidation: performedFullValidation)
                    }
                }
                do {
                    let readback = try await withTaskCancellationHandler { try await work.value } onCancel: {
                        earlyMemoPublication?.revoke()
                        work.cancel()
                    }
                    // The provisional read capability belongs only to the
                    // pending worker result. Withdraw it before the complete
                    // publication decision, including every possible retry.
                    let withdrewProvisionalReads = earlyMemoPublication?.revoke() ?? false
                    #if DEBUG
                    Task144RootObservation.recordCachedCatalogPhase("readback-resumed")
                    #endif
                    let fence = readback.fence
                    reusedPhysicalProof = readback.reusedPhysicalProof
                    #if DEBUG
                    if readback.reusedPhysicalProof { self?.localBodyPhysicalReuseCountForTesting += 1 }
                    else { self?.localBodyFullReadbackCountForTesting += 1 }
                    await self?.localBodyQualificationBeforePublicationForTesting?()
                    Task144RootObservation.recordCachedCatalogPhase("publication-hook-return")
                    #endif
                    guard let self,
                          observeAuthority(!Task.isCancelled, "cancelled"),
                          observeAuthority(self.manifestQualificationID == identity, "qualification-replaced") else {
                        noteFailure("publication", firstPublicationFailure == "none" ? "controller-absent" : firstPublicationFailure)
                        return false
                    }
                    // The validated archive has stable provenance. Renewed
                    // selectedAt/name and writer leases are not its identity.
                    // Re-read authorization and publish under the same lease
                    // lock, so an old async writer gains no renewed authority.
                    authorityClosureEntered = false
                    authorityClosurePassed = false
                    var cachedReadsPublished = false
                    #if DEBUG
                    Task144RootObservation.recordCachedCatalogPhase("publication-authority-entry")
                    var mainProbe = B2QualificationTimingProbe("main-publication", active: readback.reuseToken != nil)
                    #endif
                    // Read the SDK outside the store lock. This MainActor turn
                    // does not suspend before checking the durable authority.
                    let sameLocalSession = liveOwner != nil && liveOwner == ownerUserID
                        && self.authenticatedLocalOwner?() == liveOwner
                    published = LocalCatalogPhysicalProofStore.withLatestBinding(readback.reuseToken) {
                        #if DEBUG
                        mainProbe.mark("protected-binding-ready")
                        #endif
                        var canPublishCachedReads = false
                        let acceptedBody = Task126OwnerStoreGate.acceptLocalBodyProof(container: container, fence: fence, didAcceptProof: {
                            if let snapshot = readback.reusableSnapshot {
                                sealedPhysicalProof = repository.sealPhysicalBodyProof(snapshot, for: captured, fence: fence)
                                #if DEBUG
                                if sealedPhysicalProof { self.localBodyPhysicalSealCountForTesting += 1 }
                                #endif
                            }
                        }) {
                        authorityClosureEntered = true
                        if readback.reuseToken != nil {
                            guard let verified = readback.verifiedSnapshot,
                                  (try? repository.capturePhysicalBodyProof(for: captured, fence: fence)) == verified else {
                                _ = observeAuthority(false, "complete-physical-proof-changed-at-publication")
                                return false
                            }
                        }
                        #if DEBUG
                        mainProbe.mark("physical-snapshot-verified")
                        #endif
                        let selectedStore = SelectedShopStore(defaults: self.defaults)
                        let currentBinding = AccountBindingStore(defaults: self.defaults)
                        let currentJournal = currentBinding.pendingRecoveryJournal
                        guard observeAuthority(!Task.isCancelled, "cancelled"),
                              observeAuthority(readback.reuseToken.map {
                                  LocalCatalogPhysicalProofStore.capsuleStillMatches($0, capsuleURL: repository.physicalBodyProofURL)
                              } ?? true, "physical-proof-invalidated"),
                              observeAuthority(self.active.container === container, "active-container-changed"),
                              observeAuthority(self.active.manifest == manifest, "active-manifest-changed"),
                              observeAuthority(self.defaults.string(forKey: "mobile.shopContext.activeAccountHash.v1") == manifest.accountHash, "active-account-mismatch"),
                              observeAuthority(ownerUserID.map(AccountBindingStore.accountHash(for:)).map({ $0 == manifest.accountHash }) ?? true, "owner-argument-mismatch"),
                              observeAuthority(currentBinding.currentBinding == expectedBinding, "binding-changed"),
                              observeAuthority(currentBinding.hasPendingReplacementJournal == expectedPendingJournal, "journal-presence-changed"),
                              // Journal progress describes staging, not this active archive.
                              // Its exact replacement binding (including boundAt), mode
                              // and device must remain the same recovery authority.
                              observeAuthority(currentJournal?.replacement == expectedJournal?.replacement, "journal-replacement-changed"),
                              observeAuthority(currentJournal?.mode == expectedJournal?.mode, "journal-mode-changed"),
                              observeAuthority(currentJournal?.deviceIdentityHash == expectedJournal?.deviceIdentityHash, "journal-device-changed"),
                              observeAuthority(expectedBinding?.accountHash == manifest.accountHash, "captured-binding-account-mismatch"),
                              observeAuthority(expectedBinding?.storeIdentity == manifest.storeIdentity, "captured-binding-store-mismatch"),
                              let currentShop = observeOptional(selectedStore.selectedShop(accountHash: manifest.accountHash), "selected-shop-absent"),
                              observeAuthority(ownerUserID != nil || currentShop == expectedShop, "ownerless-selection-changed"),
                              observeAuthority(currentShop.shopID == expectedShop?.shopID, "selected-shop-changed"),
                              observeAuthority(currentShop.shopID == manifest.shopID, "selected-shop-manifest-mismatch"),
                              observeAuthority(currentShop.localStoreIdentity == manifest.storeIdentity, "selected-store-manifest-mismatch"),
                              observeAuthority(currentShop.role == expectedShop?.role, "selected-role-changed"),
                              observeAuthority(currentShop.status == expectedShop?.status, "selected-status-changed"),
                              observeAuthority(currentShop.canWrite == expectedShop?.canWrite, "selected-can-write-changed"),
                              observeAuthority(LinkedShop(shopID: currentShop.shopID, code: currentShop.code, name: currentShop.name,
                                role: currentShop.role, status: currentShop.status,
                                selectable: currentShop.selectable, canWrite: currentShop.canWrite).isValidSelection, "selected-shop-invalid"),
                              observeAuthority((try? DeviceInstallIDStore(defaults: self.defaults).requireDeviceInstallID()) == device, "device-changed"),
                              observeAuthority(device.map(DeviceInstallIDStore.identityHash(for:)) == manifest.deviceIdentityHash, "device-manifest-mismatch"),
                              observeAuthority((ownerUserID == nil || !selectedStore.hasConfirmedDeviceDenial(accountHash: manifest.accountHash,
                                shopID: manifest.shopID, deviceIdentityHash: manifest.deviceIdentityHash)), "confirmed-device-denial") else { return false }
                        #if DEBUG
                        mainProbe.mark("base-scope-authority-verified")
                        #endif
                        if expectedPendingJournal {
                            guard let journal = observeOptional(currentJournal, "journal-absent"),
                                  observeAuthority(journal.mode == .sameScopeRecovery, "journal-not-same-scope"),
                                  observeAuthority(journal.replacement.accountHash == manifest.accountHash, "journal-account-mismatch"),
                                  observeAuthority(journal.replacement.storeIdentity == manifest.storeIdentity, "journal-store-mismatch"),
                                  observeAuthority(journal.deviceIdentityHash == manifest.deviceIdentityHash, "journal-device-manifest-mismatch") else { return false }
                        }
                        // Discovery fences cloud work, including replay. A fully
                        // validated local body can still serve the same signed-in
                        // writer while discovery is unavailable. Revalidate the
                        // selection even across a switch away and back. Never
                        // set resolutionReady or renew a captured automatic scope.
                        // A pending journal was already matched to this exact
                        // active account, store and device above. Only a
                        // same-scope recovery can pass those checks. Staging
                        // does not invalidate the fully verified active copy.
                        let localOnly = sameLocalSession
                            && currentShop.canWrite
                            && selectedStore.readSelectionStamp(accountHash: manifest.accountHash) == selectionStamp
                            && selectedStore.localAuthorizationRevision == authorizationRevision
                        guard observeAuthority(selectedStore.isResolutionReady(accountHash: manifest.accountHash)
                            || localOnly, "resolution-unready") else {
                            canPublishCachedReads = readback.reuseToken != nil && ownerUserID != nil
                            return false
                        }
                        authorityClosurePassed = true
                        #if DEBUG
                        mainProbe.mark("resolution-ready")
                        #endif
                        return true
                    }
                        #if DEBUG
                        mainProbe.mark("body-proof-return")
                        #endif
                        // The exact local archive can serve reads during shop
                        // discovery even without full local write authority.
                        // Recheck the current lease and fence.
                        if canPublishCachedReads {
                            for domain in [Task126LocalReadDomain.catalog, .sessions, .priceHistory] {
                                if Task126OwnerStoreGate.acceptCurrentLocalReadProof(container: container, domain: domain,
                                        ownerUserID: ownerUserID, defaults: self.defaults,
                                        fence: fence) {
                                    cachedReadsPublished = true
                                }
                            }
                        }
                        return acceptedBody
                    }
                    #if DEBUG
                    mainProbe.mark("publication-return")
                    mainProbe.emit()
                    Task144RootObservation.recordCachedCatalogPhase("publication-authority-return")
                    #endif
                    if published { return true }
                    if readback.reuseToken != nil && !authorityClosureEntered && firstPublicationFailure == "none" {
                        _ = observeAuthority(false, "physical-proof-latest-binding-changed")
                    }
                    noteFailure("publication", authorityClosurePassed
                        ? "registered-container-or-current-physical-fence"
                        : firstPublicationFailure)
                    if cachedReadsPublished { return false }
                    if withdrewProvisionalReads, self.manifestQualificationID == identity {
                        // The failed complete publication may retry asynchronously.
                        // Withdraw the stale read presentation before that await.
                        self.localBodyQualificationRevision &+= 1
                    }
                } catch {
                    let failure = error as? LocalBodyQualificationReadbackFailure
                    let underlying = failure?.underlying ?? error
                    #if DEBUG
                    if failure?.performedFullValidation == true { self?.localBodyFullReadbackCountForTesting += 1 }
                    #endif
                    noteFailure(failure?.stage ?? "publication", Self.qualificationErrorReason(underlying))
                    // Preserve the original two-attempt checkpointChanged behavior exactly.
                    if underlying as? ShopSyncRecoveryContractError == .checkpointChanged { continue }
                    return false
                }
            }
            return false
        }
        let task: Task<Bool, Never>
        if !hasCurrentBodyProof, ownerUserID != nil {
            // Submit the detached reader before first layout holds MainActor.
            // No file work moves onto this actor; execution suspends at the
            // same worker/join awaits and retains every publication guard.
            task = Task.immediate(priority: foregroundQualificationPriority, operation: operation)
        } else {
            task = Task(priority: foregroundQualificationPriority, operation: operation)
        }
        // An immediate body may complete and synchronously request a successor.
        // Never overwrite that successor's handle with this older result.
        if manifestQualificationLaunch?.id == identity { localBodyQualificationTask = task }
        if withdrewCachedReads { localBodyQualificationRevision &+= 1 }
    }

    /// Presentation-only admission for a physically empty first bootstrap.
    /// It grants neither local mutation authority nor cloud readiness.
    func permitsScopedEmptyRoot(ownerUserID: UUID?) -> Bool {
        #if DEBUG
        if Task144RootObservation.enabled { return observeScopedEmptyRoot(ownerUserID: ownerUserID) }
        #endif
        guard let ownerUserID, let proof = emptyRootProof, let repository,
              loadFailureCode == nil, active.manifest == nil, active.container === proof.container,
              proof.scope.ownerUserID == ownerUserID,
              let current = try? Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: ownerUserID,
                defaults: defaults, allowsPendingReplacement: true),
              current.ownerUserID == proof.scope.ownerUserID,
              current.accountHash == proof.scope.accountHash,
              current.shopID == proof.scope.shopID,
              current.storeIdentity == proof.scope.storeIdentity,
              current.deviceInstallID == proof.scope.deviceInstallID,
              current.deviceIdentityHash == proof.scope.deviceIdentityHash,
              current.pendingReplacement == proof.scope.pendingReplacement,
              !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: proof.scope.accountHash,
                shopID: proof.scope.shopID, deviceIdentityHash: proof.scope.deviceIdentityHash),
              (try? repository.captureActiveMutationFence(for: active)) == proof.fence,
              (try? Task126OwnerStoreGate.revalidateAutomaticScope(current, defaults: defaults)) != nil else { return false }
        // The physically empty presentation proof survives ordinary same-shop
        // refresh; an old writer still needs its original full lease unchanged.
        return true
    }

    private func permitsEmptyQualificationReadback(scope: Task126VerifiedOwnerStoreScope,
        captured: SyncStoreActiveGeneration) -> Bool {
        guard !Task.isCancelled, loadFailureCode == nil,
              active.container === captured.container, active.manifest == nil,
              AccountBindingStore(defaults: defaults).hasPendingReplacementJournal,
              let current = try? Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: scope.ownerUserID,
                defaults: defaults, allowsPendingReplacement: true),
              current.ownerUserID == scope.ownerUserID,
              current.accountHash == scope.accountHash,
              current.shopID == scope.shopID,
              current.storeIdentity == scope.storeIdentity,
              current.deviceInstallID == scope.deviceInstallID,
              current.deviceIdentityHash == scope.deviceIdentityHash,
              current.pendingReplacement == scope.pendingReplacement,
              !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
                shopID: scope.shopID, deviceIdentityHash: scope.deviceIdentityHash),
              (try? Task126OwnerStoreGate.revalidateAutomaticScope(current, defaults: defaults)) != nil else { return false }
        return true
    }

    #if DEBUG
    private func observeScopedEmptyRoot(ownerUserID: UUID?) -> Bool {
        let observation = Task144RootObservation.Evaluation("empty-admission", callsite: "SyncStoreGeneration.permitsScopedEmptyRoot")
        var result = false
        defer { observation.finish(result) }
        guard let owner = observation.optional(ownerUserID, "owner"),
              let proof = observation.optional(emptyRootProof, "proof"),
              let repository = observation.optional(repository, "repository"),
              observation.check(loadFailureCode == nil, "load"),
              observation.check(active.manifest == nil, "manifest"),
              observation.check(active.container === proof.container, "container"),
              observation.check(proof.scope.ownerUserID == owner, "proof-owner"),
              let current = observation.attempt("capture-current", {
                  try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: owner,
                      defaults: defaults, allowsPendingReplacement: true)
              }) else { return false }
        guard observation.check(current.ownerUserID == proof.scope.ownerUserID, "owner-equal"),
              observation.check(current.accountHash == proof.scope.accountHash, "account-equal"),
              observation.check(current.shopID == proof.scope.shopID, "shop-equal"),
              observation.check(current.storeIdentity == proof.scope.storeIdentity, "full-store-equal"),
              observation.check(current.deviceInstallID == proof.scope.deviceInstallID, "install-equal"),
              observation.check(current.deviceIdentityHash == proof.scope.deviceIdentityHash, "device-equal"),
              observation.check(current.pendingReplacement == proof.scope.pendingReplacement, "full-pending-equal"),
              observation.check(!SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(
                  accountHash: proof.scope.accountHash, shopID: proof.scope.shopID,
                  deviceIdentityHash: proof.scope.deviceIdentityHash), "not-denied"),
              let fence = observation.attempt("physical-fence-read", {
                  try repository.captureActiveMutationFence(for: active)
              }),
              observation.check(fence == proof.fence, "physical-fence-equal"),
              observation.attempt("current-revalidate", {
                  try Task126OwnerStoreGate.revalidateAutomaticScope(current, defaults: defaults)
              }) != nil else { return false }
        result = true
        return true
    }

    private func observeEmptyPublicationAllowed(scope: Task126VerifiedOwnerStoreScope,
        captured: SyncStoreActiveGeneration, fence: SyncStoreActiveMutationFence,
        repository: SyncStoreGenerationRepository, ticket: UInt64) throws -> Task126VerifiedOwnerStoreScope? {
        let observation = Task144RootObservation.Evaluation("empty-publication", callsite: "SyncStoreGeneration.startEmptyRootQualification.after-await")
        var result = false
        observation.note("ticket-current", rootQualificationObservationTicket == ticket)
        defer { observation.finish(result) }
        guard observation.check(!Task.isCancelled, "not-cancelled"),
              observation.check(active.container === captured.container, "container"),
              observation.check(active.manifest == nil, "manifest"),
              let current = observation.attempt("capture-current", {
                  try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: scope.ownerUserID,
                      defaults: defaults, allowsPendingReplacement: true)
              }),
              observation.check(current.ownerUserID == scope.ownerUserID, "owner-equal"),
              observation.check(current.accountHash == scope.accountHash, "account-equal"),
              observation.check(current.shopID == scope.shopID, "shop-equal"),
              observation.check(current.storeIdentity == scope.storeIdentity, "full-store-equal"),
              observation.check(current.deviceInstallID == scope.deviceInstallID, "install-equal"),
              observation.check(current.deviceIdentityHash == scope.deviceIdentityHash, "device-equal"),
              observation.check(current.pendingReplacement == scope.pendingReplacement, "full-pending-equal"),
              observation.check(!SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(
                  accountHash: scope.accountHash, shopID: scope.shopID,
                  deviceIdentityHash: scope.deviceIdentityHash), "not-denied") else { return nil }
        let currentFence = try observation.required("physical-fence-read", {
            try repository.captureActiveMutationFence(for: captured)
        })
        guard observation.check(currentFence == fence, "physical-fence-equal") else {
            throw ShopSyncRecoveryContractError.checkpointChanged
        }
        guard observation.attempt("current-revalidate", {
            try Task126OwnerStoreGate.revalidateAutomaticScope(current, defaults: defaults)
        }) != nil else { return nil }
        result = true
        return current
    }
    private func observeStartEmptyRootQualification(ownerUserID: UUID?, repository: SyncStoreGenerationRepository) {
        let observation = Task144RootObservation.Evaluation("empty-start", callsite: "SyncStoreGeneration.startEmptyRootQualification")
        var accepted = false
        var branch = "initial-guard-denied"
        defer { observation.finish(accepted, branch: branch) }
        guard observation.check(loadFailureCode == nil, "load"),
              let ownerUserID = observation.optional(ownerUserID, "owner"),
              observation.check(AccountBindingStore(defaults: defaults).hasPendingReplacementJournal, "pending-journal") else {
            emptyRootProof = nil
            return
        }
        let scope: Task126VerifiedOwnerStoreScope
        do {
            scope = try observation.required("capture-current", {
                try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: ownerUserID,
                    defaults: defaults, allowsPendingReplacement: true)
            })
        } catch Task126OwnerStoreGateError.shopContextUnavailable {
            // Retain only a same-owner candidate during unresolved shop context.
            // Admission still requires a fresh current scope and physical fence.
            branch = "shop-context-unavailable-candidate-guard"
            guard let proof = observation.optional(emptyRootProof, "candidate-proof"),
                  observation.check(proof.scope.ownerUserID == ownerUserID, "candidate-owner"),
                  observation.check(!SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: proof.scope.accountHash,
                    shopID: proof.scope.shopID, deviceIdentityHash: proof.scope.deviceIdentityHash), "candidate-not-denied") else {
                emptyRootProof = nil
                return
            }
            branch = "shop-context-unavailable-candidate-retained"
            // Candidate retention is not presentation admission.
            return
        } catch {
            branch = Task144RootObservation.errorCategory(error)
            emptyRootProof = nil
            return
        }
        branch = "confirmed-device-denial"
        guard observation.check(!SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
                shopID: scope.shopID, deviceIdentityHash: scope.deviceIdentityHash), "not-denied") else {
            emptyRootProof = nil
            return
        }
        if permitsScopedEmptyRoot(ownerUserID: ownerUserID) {
            accepted = true; branch = "existing-empty-proof-admitted"
            return
        }
        revokeCachedReadPublication()
        localBodyQualificationTask?.cancel()
        emptyRootProof = nil
        let captured = active
        rootQualificationObservationTicket &+= 1
        let ticket = rootQualificationObservationTicket
        let revisionAtStart = localBodyQualificationRevision
        branch = "empty-task-assigned-after-existing-cancel-statement"
        localBodyQualificationTask = Task { [weak self] in
            var completion = "NOT_COMPLETED"
            defer {
                Task144RootObservation.record("empty-task-completion",
                    "ticket.\(ticket);result.\(completion);controller-present.\(self != nil);ticket-current.\(self.map { $0.rootQualificationObservationTicket == ticket } ?? false);revision-changed.\(self.map { $0.localBodyQualificationRevision != revisionAtStart } ?? false)",
                    callsite: "SyncStoreGeneration.startEmptyRootQualification")
            }
            for _ in 0..<2 {
                guard self?.permitsEmptyQualificationReadback(scope: scope, captured: captured) == true else { return false }
                let work = Task.detached(priority: .utility) {
                    var stage = "check-cancellation"
                    do {
                    try Task.checkCancellation()
                    stage = "physical-fence-before"
                    let before = try repository.captureActiveMutationFence(for: captured)
                    stage = "existing-nine-empty-fetches"
                    let context = ModelContext(captured.container); context.autosaveEnabled = false
                    func requireEmpty<Model: PersistentModel>(_ type: Model.Type) throws {
                        try Task.checkCancellation()
                        var descriptor = FetchDescriptor<Model>(); descriptor.fetchLimit = 1
                        guard try context.fetch(descriptor).isEmpty else { throw SyncStoreGenerationError.activationReadBackFailed }
                    }
                    try requireEmpty(Product.self); try requireEmpty(Supplier.self); try requireEmpty(ProductCategory.self)
                    try requireEmpty(ProductPrice.self); try requireEmpty(HistoryEntry.self)
                    try requireEmpty(LocalPendingChange.self); try requireEmpty(SyncEventOutboxEntry.self)
                    try requireEmpty(SupabaseCatalogBaselineRun.self); try requireEmpty(SupabaseCatalogBaselineRecord.self)
                    stage = "physical-fence-after"
                    let after = try repository.captureActiveMutationFence(for: captured)
                    stage = "physical-fence-equality"
                    guard before == after else { throw ShopSyncRecoveryContractError.checkpointChanged }
                    return after
                    } catch {
                        Task144RootObservation.record("empty-worker-error", "ticket.\(ticket);stage.\(stage);error.\(Task144RootObservation.errorCategory(error))",
                            callsite: "SyncStoreGeneration.startEmptyRootQualification.worker")
                        throw error
                    }
                }
                do {
                    let fence = try await withTaskCancellationHandler { try await work.value } onCancel: {
                        Task144RootObservation.record("empty-worker-cancel", "ticket.\(ticket);existing-cancel-handler.entered",
                            callsite: "SyncStoreGeneration.startEmptyRootQualification.on-cancel")
                        work.cancel()
                    }
                    await self?.localBodyQualificationBeforePublicationForTesting?()
                    guard let self else {
                        completion = "self-absent"
                        return false
                    }
                    guard let current = try self.observeEmptyPublicationAllowed(scope: scope, captured: captured,
                        fence: fence, repository: repository, ticket: ticket) else {
                        completion = "after-await-guard-denied"
                        return false
                    }
                    self.emptyRootProof = EmptyRootProof(scope: current, container: captured.container, fence: fence)
                    self.localBodyQualificationRevision &+= 1
                    completion = "published"
                    return true
                } catch {
                    completion = Task144RootObservation.errorCategory(error)
                    if error as? ShopSyncRecoveryContractError == .checkpointChanged { continue }
                    return false
                }
            }
            return false
        }
        accepted = true
    }

    #endif

    private func startEmptyRootQualification(ownerUserID: UUID?, repository: SyncStoreGenerationRepository) {
        #if DEBUG
        if Task144RootObservation.enabled {
            observeStartEmptyRootQualification(ownerUserID: ownerUserID, repository: repository)
            return
        }
        #endif
        guard loadFailureCode == nil, let ownerUserID,
              AccountBindingStore(defaults: defaults).hasPendingReplacementJournal else {
            emptyRootProof = nil
            return
        }
        let scope: Task126VerifiedOwnerStoreScope
        do {
            scope = try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: ownerUserID,
                defaults: defaults, allowsPendingReplacement: true)
        } catch Task126OwnerStoreGateError.shopContextUnavailable {
            // Retain only a same-owner candidate during unresolved shop context.
            // Admission still requires a fresh current scope and physical fence.
            guard let proof = emptyRootProof, proof.scope.ownerUserID == ownerUserID,
                  !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: proof.scope.accountHash,
                    shopID: proof.scope.shopID, deviceIdentityHash: proof.scope.deviceIdentityHash) else {
                emptyRootProof = nil
                return
            }
            return
        } catch {
            emptyRootProof = nil
            return
        }
        guard !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
                shopID: scope.shopID, deviceIdentityHash: scope.deviceIdentityHash) else {
            emptyRootProof = nil
            return
        }
        if permitsScopedEmptyRoot(ownerUserID: ownerUserID) { return }
        revokeCachedReadPublication()
        localBodyQualificationTask?.cancel()
        emptyRootProof = nil
        let captured = active
        localBodyQualificationTask = Task { [weak self] in
            // Retry only a changed physical readback, with the same captured
            // scope and every current publication guard evaluated afresh.
            for _ in 0..<2 {
                guard self?.permitsEmptyQualificationReadback(scope: scope, captured: captured) == true else { return false }
                let work = Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    let before = try repository.captureActiveMutationFence(for: captured)
                    let context = ModelContext(captured.container); context.autosaveEnabled = false
                    func requireEmpty<Model: PersistentModel>(_ type: Model.Type) throws {
                        try Task.checkCancellation()
                        var descriptor = FetchDescriptor<Model>(); descriptor.fetchLimit = 1
                        guard try context.fetch(descriptor).isEmpty else { throw SyncStoreGenerationError.activationReadBackFailed }
                    }
                    try requireEmpty(Product.self); try requireEmpty(Supplier.self); try requireEmpty(ProductCategory.self)
                    try requireEmpty(ProductPrice.self); try requireEmpty(HistoryEntry.self)
                    try requireEmpty(LocalPendingChange.self); try requireEmpty(SyncEventOutboxEntry.self)
                    try requireEmpty(SupabaseCatalogBaselineRun.self); try requireEmpty(SupabaseCatalogBaselineRecord.self)
                    let after = try repository.captureActiveMutationFence(for: captured)
                    guard before == after else { throw ShopSyncRecoveryContractError.checkpointChanged }
                    return after
                }
                do {
                    let fence = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                    #if DEBUG
                    await self?.localBodyQualificationBeforePublicationForTesting?()
                    #endif
                    guard let self, !Task.isCancelled, self.active.container === captured.container,
                          self.active.manifest == nil,
                          let current = try? Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: scope.ownerUserID,
                            defaults: self.defaults, allowsPendingReplacement: true),
                          current.ownerUserID == scope.ownerUserID,
                          current.accountHash == scope.accountHash,
                          current.shopID == scope.shopID,
                          current.storeIdentity == scope.storeIdentity,
                          current.deviceInstallID == scope.deviceInstallID,
                          current.deviceIdentityHash == scope.deviceIdentityHash,
                          current.pendingReplacement == scope.pendingReplacement,
                          !SelectedShopStore(defaults: self.defaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
                            shopID: scope.shopID, deviceIdentityHash: scope.deviceIdentityHash) else { return false }
                    guard try repository.captureActiveMutationFence(for: captured) == fence else {
                        throw ShopSyncRecoveryContractError.checkpointChanged
                    }
                    guard (try? Task126OwnerStoreGate.revalidateAutomaticScope(current, defaults: self.defaults)) != nil else { return false }
                    self.emptyRootProof = EmptyRootProof(scope: current, container: captured.container, fence: fence)
                    self.localBodyQualificationRevision &+= 1
                    return true
                } catch {
                    if error as? ShopSyncRecoveryContractError == .checkpointChanged { continue }
                    return false
                }
            }
            return false
        }
    }

    #if DEBUG
    /// Model the end of one test-owned controller's lifetime before another
    /// controller opens its files. Drain the actual workers and reject even a
    /// didCommit maintenance callback still queued to MainActor.
    func retireLocalQualificationsForTesting() async {
        qualificationRetiredForTesting = true
        manifestQualificationRequested = false
        revokeCachedReadPublication()
        let refresh = durableQualificationRefreshTask
        let qualification = localBodyQualificationTask
        refresh?.cancel()
        qualification?.cancel()
        _ = await qualification?.value
        await refresh?.value
        durableQualificationRefreshTask = nil
        localBodyQualificationTask = nil
    }
    #endif

    func awaitLocalBodyQualification() async -> Bool {
        if let localBodyQualificationTask { return await localBodyQualificationTask.value }
        return active.manifest == nil || Task126OwnerStoreGate.hasCurrentLocalBodyProof(active.container)
    }

    func existingStaging(scope: Task126VerifiedOwnerStoreScope, generationID: UUID,
        requiresAcceptedPrefix: Bool = true) throws -> SyncStoreGenerationHandle {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        return try repository.existingStaging(scope: scope, generationID: generationID, requiresAcceptedPrefix: requiresAcceptedPrefix)
    }

    func prepareStaging(
        accountHash: String,
        shopID: UUID,
        storeIdentity: LocalStoreIdentity,
        deviceIdentityHash: String,
        resumeGenerationID: UUID? = nil
    ) throws -> SyncStoreGenerationHandle {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        return try repository.prepareStaging(
            accountHash: accountHash,
            shopID: shopID,
            storeIdentity: storeIdentity,
            deviceIdentityHash: deviceIdentityHash,
            resumeGenerationID: resumeGenerationID
        )
    }

    func captureMutationFence(
        for staging: SyncStoreGenerationHandle
    ) throws -> SyncStoreGenerationMutationFence {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        return try repository.captureMutationFence(for: staging)
    }

    func validateMutationFence(
        _ expected: SyncStoreGenerationMutationFence,
        for staging: SyncStoreGenerationHandle
    ) throws {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        try repository.validateMutationFence(expected, for: staging)
    }

    func activate(
        _ staging: SyncStoreGenerationHandle,
        mutationFence: SyncStoreGenerationMutationFence,
        checkpointBeforeDownload: ShopSyncRecoveryCheckpoint,
        checkpoint: ShopSyncRecoveryCheckpoint,
        localVerification: ShopSyncRecoveryLocalVerificationReceipt,
        baselineRunID: UUID,
        journal: AccountRecoveryJournalSnapshot,
        scope: Task126VerifiedOwnerStoreScope,
        activatedAt: Date = Date()
    ) async throws -> SyncStoreGenerationManifest {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        try Task.checkCancellation()
        guard scope.accountHash == staging.accountHash,
              scope.shopID == staging.shopID,
              scope.storeIdentity == staging.storeIdentity,
              scope.deviceIdentityHash == staging.deviceIdentityHash,
              scope.pendingReplacement == journal.replacement else {
            throw SyncStoreGenerationError.stagingScopeChanged
        }
        let defaults = self.defaults
        let capturedActive = active
        let activeContainer = capturedActive.container
        var publicationFence = mutationFence
        var sourceFence: SyncStoreActiveMutationFence?
        if journal.mode == .sameScopeRecovery {
            // C is immutable and verified before the only owned overlay.
            // Source scans and staging writes run off the UI thread without
            // holding the Save/ACK lease. A source write forces bounded retry.
            let preparation = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                try repository.validateMutationFence(mutationFence, for: staging)
                let before = try repository.captureActiveMutationFence(for: capturedActive)
                repository.observeLocalWorkBoundary(.beforeLocalWorkTransfer)
                try SameScopeRecoveryLocalWorkTransfer.apply(
                    from: activeContainer, to: staging.container, scope: scope,
                    sourceGenerationID: capturedActive.manifest?.generationID, stagingGenerationID: staging.generationID
                )
                let after = try repository.captureActiveMutationFence(for: capturedActive)
                guard before == after else { throw ShopSyncRecoveryContractError.checkpointChanged }
                try Task.checkCancellation()
                return (after, try repository.captureMutationFence(for: staging))
            }
            let prepared = try await withTaskCancellationHandler {
                try await preparation.value
            } onCancel: {
                preparation.cancel()
            }
            sourceFence = prepared.0
            publicationFence = prepared.1
            repository.observeLocalWorkBoundary(.afterLocalWorkPreparation)
        }
        // This is the single publication boundary. It intentionally runs
        // synchronously on MainActor: durable manifest rename, in-process
        // container switch, retired-container registration, journal/binding/
        // watermark publication and lease invalidation must all happen before
        // a queued user writer can enter the non-recursive gate.
        #if DEBUG
        defer { Task144RootObservation.performanceMark("cutoverReleased", facts: "lease-invalidating-call-returned") }
        #endif
        return try Task126OwnerStoreGate.withValidatedAutomaticScopeLeaseInvalidated(
            expectedGeneration: scope.leaseGeneration
        ) {
            #if DEBUG
            Task144RootObservation.performanceMark("cutoverEntered", facts: "inside-physical-publication-lease")
            #endif
            try Task.checkCancellation()
            guard active.container === activeContainer,
                  active.presentationID == capturedActive.presentationID else {
                throw ShopSyncRecoveryContractError.checkpointChanged
            }
            if let sourceFence,
               try repository.captureActiveMutationFence(for: capturedActive) != sourceFence {
                throw ShopSyncRecoveryContractError.checkpointChanged
            }
            let activated = try repository.activate(
                staging,
                mutationFence: publicationFence,
                checkpointBeforeDownload: checkpointBeforeDownload,
                checkpoint: checkpoint,
                localVerification: localVerification,
                baselineRunID: baselineRunID,
                journal: journal,
                activatedAt: activatedAt
            )
            guard let manifest = activated.manifest else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
            Task126OwnerStoreGate.replaceActiveGenerationContainerWithLeaseHeld(
                old: activeContainer,
                new: activated.container,
                manifest: manifest
            )
            Task126OwnerStoreGate.configureLocalBodyFenceWithLeaseHeld(container: activated.container, proven: true,
                invalidateDurableProof: { [weak repository] in
                    guard let repository else { throw SyncStoreGenerationError.unavailable }
                    try repository.invalidatePhysicalBodyProof(for: manifest)
                },
                didCommit: { [weak self] owner in
                    Task.detached { @MainActor [weak self] in
                        self?.scheduleDurableQualificationRefresh(generationID: manifest.generationID, ownerUserID: owner)
                    }
                },
                provider: { [weak container = activated.container, weak repository] in
                    guard let container, let repository else { return nil }
                    return try? repository.captureActiveMutationFence(for: .init(container: container, manifest: manifest))
                })
            #if DEBUG
            if Task144RootObservation.enabled {
                rootQualificationObservationTicket &+= 1
                Task144RootObservation.record("empty-task-invalidation", "branch.activation-cancel", callsite: "SyncStoreGeneration.activate")
            }
            #endif
            manifestQualificationID = nil
            manifestQualificationStartedOwner = nil
            manifestQualificationRequested = false
            manifestQualificationOwner = nil
            emptyPublicationSuccessorBudget = 0
            revokeCachedReadPublication()
            localBodyQualificationTask?.cancel()
            localBodyQualificationTask = nil
            // Never roll back to the retired container after the durable
            // pointer rename. A metadata failure leaves the new generation
            // active and the durable recovery journal fail-closed for retry.
            sameScopeRecoveryHostPublication = nil
            presentationBoundaryObserver?(activated.presentationID)
            active = activated
            guard AccountBindingStore(defaults: defaults)
                .commitActivatedGenerationWithLeaseHeld(manifest) else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
            // Bind the actual committed cutover before this MainActor turn yields.
            // No scope recapture, callback or durable write is added inside the lease.
            if journal.mode == .sameScopeRecovery,
               let progressInvocationID = SyncRecoveryProgressContext.invocationID {
                sameScopeRecoveryHostPublication = SyncSameScopeRecoveryHostPublication(
                    progressInvocationID: progressInvocationID,
                    retiringLease: .init(presentationID: capturedActive.presentationID,
                                         containerIdentity: ObjectIdentifier(capturedActive.container)),
                    publishedLease: .init(presentationID: activated.presentationID,
                                          containerIdentity: ObjectIdentifier(activated.container)),
                    recoveryIdentity: SyncOrchestrator.automaticRecoveryResumeIdentity(for: journal))
            }
            loadFailureCode = nil
            return manifest
        }
    }

    func quarantine(_ staging: SyncStoreGenerationHandle) {
        repository?.markStagingQuarantined(staging)
    }

    /// Publishes durable proof that checkpoint C matched the active manifest.
    /// This marker is fsynced before the recovery journal may be cleared.
    func markRecoveryFinalized(
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> SyncStoreGenerationManifest {
        guard let repository,
              let manifest = active.manifest,
              manifest.accountHash == scope.accountHash,
              manifest.shopID == scope.shopID,
              manifest.storeIdentity == scope.storeIdentity,
              manifest.deviceIdentityHash == scope.deviceIdentityHash else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(
            scope,
            defaults: defaults
        ) {
            try Task.checkCancellation()
            try repository.markRecoveryFinalized(manifest)
        }
        return manifest
    }

    /// Recovery completion changes provenance outside the generation's body:
    /// finalization is fsynced, then the journal mirror/file are removed and
    /// fsynced by AccountBindingStore. Preserve those guards and seal the FINAL
    /// context only while the same live, already qualified body remains current.
    /// A crash before this optional seal leaves an ordinary authenticated miss.
    @discardableResult
    func sealFinalizedLocalBodyProof(ownerUserID: UUID) -> Bool {
        var sealed = false
        #if DEBUG
        let sealBeganNS = DispatchTime.now().uptimeNanoseconds
        var sealAuthorityNS: UInt64 = 0, sealBodyNS: UInt64 = 0, sealFenceNS: UInt64 = 0
        var sealSnapshotNS: UInt64 = 0, sealPersistNS: UInt64 = 0
        defer {
            Self.qualificationLogger.notice("populated-qualification-physical kind.finalization-seal completed.\(sealed, privacy: .public) elapsed_ns.\(DispatchTime.now().uptimeNanoseconds &- sealBeganNS, privacy: .public)")
            NSLog("TASK146_FINAL_SEAL_TIMING pid.%d start_ns.%llu authority_ns.%llu body_ns.%llu fence_ns.%llu snapshot_ns.%llu persist_ns.%llu", ProcessInfo.processInfo.processIdentifier, sealBeganNS, sealAuthorityNS, sealBodyNS, sealFenceNS, sealSnapshotNS, sealPersistNS)
        }
        #endif
        guard let repository, let manifest = active.manifest else { return false }
        do {
            // Journal cleanup invalidated its captured lease. This fresh scope
            // must independently prove ordinary owner/shop/device authority.
            let scope = try Task126OwnerStoreGate.captureAutomaticScope(ownerUserID: ownerUserID, defaults: defaults)
            guard scope.pendingReplacement == nil,
                  scope.accountHash == manifest.accountHash, scope.shopID == manifest.shopID,
                  scope.storeIdentity == manifest.storeIdentity,
                  scope.deviceIdentityHash == manifest.deviceIdentityHash else { return false }
            sealed = try Task126OwnerStoreGate.withValidatedAutomaticScopeLease(scope, defaults: defaults) {
                guard Task126OwnerStoreGate.activeManifestWithLeaseHeld(active.container) == manifest,
                      !SelectedShopStore(defaults: defaults).hasConfirmedDeviceDenial(accountHash: scope.accountHash,
                        shopID: scope.shopID, deviceIdentityHash: scope.deviceIdentityHash),
                      try repository.isRecoveryFinalized(manifest) else { return false }
                #if DEBUG
                sealAuthorityNS = DispatchTime.now().uptimeNanoseconds
                #endif
                // This original guard requires the registered active container's
                // accepted RAM body fence to still equal its actual file fence.
                try Task126OwnerStoreGate.validateLocalMutationContainerWithLeaseHeld(active.container)
                #if DEBUG
                sealBodyNS = DispatchTime.now().uptimeNanoseconds
                #endif
                let fence = try repository.captureActiveMutationFence(for: active)
                #if DEBUG
                sealFenceNS = DispatchTime.now().uptimeNanoseconds
                #endif
                let snapshot = try repository.capturePhysicalBodyProof(for: active, fence: fence)
                #if DEBUG
                sealSnapshotNS = DispatchTime.now().uptimeNanoseconds
                #endif
                // Recapture and existing capsule-fsync/latest-Keychain ordering
                // remain unchanged; no old context, file or anchor is copied.
                let persisted = repository.sealPhysicalBodyProof(snapshot, for: active, fence: fence)
                #if DEBUG
                sealPersistNS = DispatchTime.now().uptimeNanoseconds
                #endif
                return persisted
            }
            return sealed
        } catch { return false }
    }

    func isActiveRecoveryFinalized(
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> Bool {
        guard let repository,
              let manifest = active.manifest,
              manifest.accountHash == scope.accountHash,
              manifest.shopID == scope.shopID,
              manifest.storeIdentity == scope.storeIdentity,
              manifest.deviceIdentityHash == scope.deviceIdentityHash else {
            return false
        }
        return try repository.isRecoveryFinalized(manifest)
    }

    func resetStaging(_ staging: SyncStoreGenerationHandle) throws {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        try repository.resetStaging(staging)
    }

    func validateResourceBudget(_ staging: SyncStoreGenerationHandle) throws {
        guard let repository else { throw SyncStoreGenerationError.unavailable }
        try repository.validateResourceBudget(for: staging)
    }

    func restoreActivatedMetadataIfAuthorized(
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> SyncStoreGenerationManifest {
        guard let manifest = active.manifest,
              manifest.accountHash == scope.accountHash,
              manifest.shopID == scope.shopID,
              manifest.storeIdentity == scope.storeIdentity,
              manifest.deviceIdentityHash == scope.deviceIdentityHash,
              DeviceInstallIDStore.identityHash(
                for: try DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID()
              ) == scope.deviceIdentityHash,
              try Self.restoreActivatedMetadata(
                manifest,
                defaults: defaults,
                expectedLeaseGeneration: scope.leaseGeneration
              ) else {
            throw SyncStoreGenerationError.activationReadBackFailed
        }
        return manifest
    }

    private static func restoreActivatedMetadata(
        _ manifest: SyncStoreGenerationManifest,
        defaults: UserDefaults,
        expectedLeaseGeneration: UInt64
    ) throws -> Bool {
        let bindingStore = AccountBindingStore(defaults: defaults)
        return try bindingStore.commitActivatedGeneration(
            manifest,
            expectedLeaseGeneration: expectedLeaseGeneration
        )
    }
}

nonisolated struct SameScopeRecoveryActiveWorkSnapshot: Sendable, Equatable {
    let pendingLocalCount: Int
    let outboxCount: Int

    var isDrained: Bool {
        pendingLocalCount == 0 && outboxCount == 0
    }
}

nonisolated enum SameScopeRecoveryActiveWorkInspector {
    // Escludi solo gli stati terminali noti. Anche gli stati sconosciuti di altri
    // negozi devono arrivare alla validazione.
    private static func pendingDescriptor() -> FetchDescriptor<LocalPendingChange> {
        FetchDescriptor<LocalPendingChange>(predicate: #Predicate {
            $0.statusRaw != "superseded" && $0.statusRaw != "acknowledged"
        })
    }

    private static func historyDescriptor() -> FetchDescriptor<HistoryEntry> {
        FetchDescriptor<HistoryEntry>(predicate: #Predicate {
            $0.remotePayloadFingerprint == nil || $0.localChangeRevision > $0.lastSyncedLocalRevision
        })
    }

    /// Bounded materialization for synchronous continuation admission/readback.
    /// Unknown or foreign active work is deliberately rejected as well. SQL
    /// may still scan retained rows; this does not claim constant query cost.
    static func isContinuationDrained(container: ModelContainer) throws -> Bool {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        guard try ManualPendingAtomicRequestStore.protectedChangeIDs(context: context).isEmpty else { return false }
        let resolved = try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context)
        var pending = pendingDescriptor()
        pending.fetchLimit = resolved.count + 1
        guard try context.fetch(pending).allSatisfy({ resolved.contains($0.changeID) }) else { return false }
        let terminalOutboxStatuses: [String] = [
            "sent", "blockedContract", "blockedAuth", "blockedSchema", "dead", "localOnly"
        ]
        var outbox = FetchDescriptor<SyncEventOutboxEntry>(
            predicate: #Predicate<SyncEventOutboxEntry> { entry in
                !terminalOutboxStatuses.contains(entry.statusRaw)
            }
        )
        outbox.fetchLimit = 1
        guard try context.fetch(outbox).isEmpty else { return false }
        var history = historyDescriptor()
        history.fetchLimit = 1
        return try context.fetch(history).isEmpty
    }

    static func snapshot(
        container: ModelContainer,
        scope: Task126VerifiedOwnerStoreScope
    ) throws -> SameScopeRecoveryActiveWorkSnapshot {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let expectedOwner = scope.ownerUserID.uuidString.lowercased()
        let expectedStore = scope.storeIdentity.storeId
        let resolved = try LocalCatalogConflictResolutionStore.resolvedChangeIDs(context: context)
        let manualRequests = try ManualPendingAtomicRequestStore.blockingChangeIDs(context: context, scope: scope)
        var activePending = manualRequests.isEmpty ? 0 : 1

        for change in try context.fetch(pendingDescriptor()) {
            guard let status = LocalPendingChangeStatus(rawValue: change.statusRaw) else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
            guard !status.isTerminal else { continue }
            guard change.ownerUserID == expectedOwner,
                  Task126OwnerStoreScope.normalizedStoreId(change.storeId) == expectedStore else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
            if resolved.contains(change.changeID) { continue }
            activePending += 1
        }

        // Il ciclo conta già tutte le modifiche attive, inclusi i limiti di importazione.
        // Solo la cronologia modificata può aggiungere lavoro senza una riga pendente.
        let shopID = UUID(uuidString: expectedStore)
        if try context.fetch(historyDescriptor()).contains(where: { entry in
            entry.isCompatibleWithHistoryScope(
                ownerUserID: scope.ownerUserID,
                selectedShopID: shopID,
                storeIdentity: scope.storeIdentity
            )
        }) {
            activePending = max(activePending, 1)
        }

        var activeOutbox = 0
        let localOnly = "localOnly"
        for entry in try context.fetch(FetchDescriptor<SyncEventOutboxEntry>(predicate: #Predicate {
            $0.statusRaw != localOnly
        })) {
            guard let status = SyncEventOutboxStatus(rawValue: entry.statusRaw) else {
                throw SyncStoreGenerationError.activationReadBackFailed
            }
            switch status {
            case .sent, .blockedContract, .blockedAuth, .blockedSchema, .dead, .localOnly:
                continue
            case .pending, .sending, .failedRetryable:
                guard entry.ownerUserID == expectedOwner,
                      Task126OwnerStoreScope.normalizedStoreId(entry.storeId) == expectedStore else {
                    throw SyncStoreGenerationError.activationReadBackFailed
                }
                activeOutbox += 1
            }
        }

        return SameScopeRecoveryActiveWorkSnapshot(
            pendingLocalCount: activePending,
            outboxCount: activeOutbox
        )
    }
}
