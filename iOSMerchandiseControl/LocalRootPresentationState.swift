import Combine
import Foundation
import SwiftUI
import SwiftData

/// Presentation receipt for one durable Save, not a queue or cloud authority.
/// Only immutable values cross the store-generation boundary.
nonisolated struct LocalProductSaveReceipt: Equatable, Sendable {
    let remoteID: UUID?
    let barcode: String
    let productFingerprint: String
    let supplierRemoteID: UUID?
    let categoryRemoteID: UUID?
    let accountHash: String
    let storeIdentity: LocalStoreIdentity
    let shopID: UUID
    let deviceIdentityHash: String
    let intents: [LocalPendingChangeCASToken]

    init(product: Product, manifest: SyncStoreGenerationManifest, intents: [LocalPendingChangeCASToken]) {
        remoteID = product.remoteID; barcode = product.barcode
        productFingerprint = Self.businessSaveFingerprint(product)
        supplierRemoteID = product.supplier?.remoteID; categoryRemoteID = product.category?.remoteID
        accountHash = manifest.accountHash; storeIdentity = manifest.storeIdentity
        shopID = manifest.shopID; deviceIdentityHash = manifest.deviceIdentityHash
        self.intents = intents
    }

    func matches(_ manifest: SyncStoreGenerationManifest?) -> Bool {
        guard let manifest else { return false }
        return accountHash == manifest.accountHash && storeIdentity == manifest.storeIdentity
            && shopID == manifest.shopID && deviceIdentityHash == manifest.deviceIdentityHash
    }

    func matches(_ product: Product, readback: LocalProductSaveReadback? = nil) -> Bool {
        (remoteID.map { $0 == product.remoteID } ?? (barcode == product.barcode))
            && product.supplier?.remoteID == (supplierRemoteID ?? readback?.supplierRemoteID)
            && product.category?.remoteID == (categoryRemoteID ?? readback?.categoryRemoteID)
            && productFingerprint == Self.businessSaveFingerprint(product)
    }

    /// The user's body and relation names identify this Save. Assigning IDs
    /// to its new relations is ACK metadata, while existing IDs stay fenced
    /// above. Canonical sync fingerprints and immutable intent tokens do not
    /// use this presentation-only identity.
    private static func businessSaveFingerprint(_ product: Product) -> String {
        let parts = [ManualPushFingerprintNormalizer.product(barcode: product.barcode,
            itemNumber: product.itemNumber, productName: product.productName,
            secondProductName: product.secondProductName, purchasePrice: product.purchasePrice,
            retailPrice: product.retailPrice, stockQuantity: product.stockQuantity,
            supplierRemoteID: nil, categoryRemoteID: nil).canonicalString,
            ManualPushFingerprintNormalizer.supplier(name: product.supplier?.name).canonicalString,
            ManualPushFingerprintNormalizer.category(name: product.category?.name).canonicalString]
        return LocalPendingChangeLogicalKey.privacyHash(parts.map { "\($0.utf8.count):\($0)" }.joined(separator: "|"))
    }

    /// ACK is written only by the typed response/CAS path. Another record's
    /// pending state, a local-only body proof, or an old A ACK cannot confirm B.
    func isCloudConfirmed(by changes: [LocalPendingChange]) -> Bool {
        guard !intents.isEmpty, intents.count <= 5, changes.count == intents.count,
              Set(intents.map(\.changeID)).count == intents.count else { return false }
        return intents.allSatisfy { acknowledgedChange(for: $0, changes: changes) != nil }
    }

    /// Only the exact qualified ACK for this Save's relation intent may bind
    /// a previously absent remote ID. Same-name foreign IDs are never wildcards.
    func readback(by changes: [LocalPendingChange]) -> LocalProductSaveReadback {
        func relatedID(_ kind: LocalPendingChangeEntityKind) -> UUID? {
            let matching = intents.filter { $0.entityKindRaw == kind.rawValue }
            guard matching.count == 1, let intent = matching.first,
                  let acknowledged = acknowledgedChange(for: intent, changes: changes) else { return nil }
            return acknowledged.entityRemoteID
        }
        return LocalProductSaveReadback(isCloudConfirmed: isCloudConfirmed(by: changes),
            supplierRemoteID: supplierRemoteID ?? relatedID(.supplier),
            categoryRemoteID: categoryRemoteID ?? relatedID(.productCategory))
    }

    private func acknowledgedChange(for intent: LocalPendingChangeCASToken,
                                    changes: [LocalPendingChange]) -> LocalPendingChange? {
        guard intents.count <= 5, changes.count == intents.count else { return nil }
        let matching = changes.filter { $0.changeID == intent.changeID }
        guard matching.count == 1, let change = matching.first,
              let ownerRaw = intent.ownerUserID, let owner = UUID(uuidString: ownerRaw),
              AccountBindingStore.accountHash(for: owner) == accountHash,
              let fingerprint = intent.intendedFingerprintHash, !fingerprint.isEmpty else { return nil }
        guard change.statusRaw == LocalPendingChangeStatus.acknowledged.rawValue
            && change.idempotencyKey == intent.idempotencyKey
            && change.ownerUserID == intent.ownerUserID && change.ownerHash == accountHash
            && change.storeId == storeIdentity.storeId && change.localStoreId == storeIdentity.localStoreId
            && change.syncProtocolVersion == storeIdentity.syncProtocolVersion
            && change.schemaVersion == storeIdentity.schemaVersion && change.storeEpoch == storeIdentity.storeEpoch
            && change.recordSchemaVersion == intent.recordSchemaVersion
            && change.entityKindRaw == intent.entityKindRaw && change.originRaw == intent.originRaw
            && change.intendedFingerprintHash == intent.intendedFingerprintHash
            && change.supersededByChangeID == nil else { return nil }
        return change
    }
}

nonisolated struct LocalProductSaveReadback: Equatable, Sendable {
    let isCloudConfirmed: Bool
    let supplierRemoteID: UUID?
    let categoryRemoteID: UUID?
}

/// Only value state crosses a generation boundary. SwiftData models, image
/// operations and runtime admission tokens remain owned by the mounted root.
@MainActor
final class LocalRootPresentationState: ObservableObject {
    struct EditorDraft: Equatable {
        var remoteID: UUID?
        var originalBarcode: String
        var baseline: ProductDraft?
        var barcode: String
        var name: String
        var secondName: String
        var itemNumber: String
        var purchasePrice: String
        var retailPrice: String
        var stockQuantity: String
        var supplierName: String
        var categoryName: String
        var focusedField: String?
        var selectionLowerBound: Int? = nil
        var selectionUpperBound: Int? = nil
        var scrollOffsetX: Double? = nil
        var scrollOffsetY: Double? = nil
    }

    struct CatalogConflictReviewRequest: Identifiable, Equatable {
        let id: UUID
        let remoteID: UUID
        let changeID: String
    }

    struct Values {
        var selectedTab: Int?
        var databaseSection = "products"
        var barcodeFilter = ""
        var exactBarcode: Data?
        var namedEntityFilter = ""
        var storefrontFilter = "all"
        var productScrollAnchor: Data?
        var editor: EditorDraft?
        var savedProduct: LocalProductSaveReceipt?
        var catalogConflictReviewRequest: CatalogConflictReviewRequest?
    }

    /// Only a query and a scroll target cross the first activation. No rows,
    /// continuation tokens, permission decisions or model references survive.
    struct CatalogPosition {
        let owner: UUID
        let shop: UUID
        let deviceHash: String
        let filter: String
        let anchor: Data?
        let exact: Data?
        let stillCurrent: @MainActor () -> Bool
    }

    private var pendingPosition: CatalogPosition?

    func rememberCatalogPosition(_ position: CatalogPosition?, presentationID: String?) {
        guard let presentationID, presentationID == self.presentationID, scope == nil else { return }
        pendingPosition = position
    }

    func resumeCatalog(presentationID: String) -> Values? {
        guard self.presentationID == presentationID, localAccessAdmitted,
              let scope, let position = pendingPosition else { return nil }
        pendingPosition = nil
        guard scope.shopID == position.shop, scope.deviceIdentityHash == position.deviceHash,
              scope.accountHash == AccountBindingStore.accountHash(for: position.owner),
              position.stillCurrent() else { return nil }
        values.barcodeFilter = position.filter
        values.productScrollAnchor = position.anchor
        values.exactBarcode = position.exact
        return values
    }

    private struct Scope: Equatable {
        let accountHash: String
        let storeIdentity: LocalStoreIdentity
        let shopID: UUID
        let deviceIdentityHash: String
    }

    // This publisher deliberately never fires from the activation observer,
    // which runs under the existing store-generation publication lease.
    let objectWillChange = ObservableObjectPublisher()
    private var presentationID: String?
    private var scope: Scope?
    private var localAccessAdmitted = false
    private var values = Values()

    var currentPresentationID: String? { presentationID }

    func isCurrent(presentationID: String?) -> Bool {
        presentationID == nil || presentationID == self.presentationID
    }

    func advanceStoreGeneration(presentationID: String) {
        self.presentationID = presentationID
        localAccessAdmitted = false
    }

    func admit(
        manifest: SyncStoreGenerationManifest?,
        ownerUserID: UUID?,
        presentationID: String,
        localAccessPermitted: Bool
    ) -> Values? {
        guard self.presentationID == presentationID else { return nil }
        guard let manifest, let ownerUserID,
              manifest.accountHash == AccountBindingStore.accountHash(for: ownerUserID) else {
            scope = nil
            localAccessAdmitted = false
            values = Values()
            return nil
        }
        let current = Scope(accountHash: manifest.accountHash, storeIdentity: manifest.storeIdentity,
            shopID: manifest.shopID, deviceIdentityHash: manifest.deviceIdentityHash)
        if scope != current {
            scope = current
            values = Values()
        }
        // Temporary qualification protects presentation without deleting the
        // same-scope value draft. A foreign scope was cleared above.
        localAccessAdmitted = localAccessPermitted
        return localAccessAdmitted ? values : nil
    }

    func update(presentationID: String?, _ mutation: (inout Values) -> Void) {
        guard let presentationID, presentationID == self.presentationID, scope != nil, localAccessAdmitted else { return }
        mutation(&values)
    }

    // A data-free hint for deciding whether to mount the native editor presenter.
    // The presenter still requalifies the current generation, owner and scope.
    func hasRetainedEditor(presentationID: String) -> Bool {
        presentationID == self.presentationID && values.editor != nil
    }

    func savedProduct(presentationID: String?) -> LocalProductSaveReceipt? {
        guard presentationID == self.presentationID, scope != nil, localAccessAdmitted else { return nil }
        return values.savedProduct
    }

    /// Navigation carries identifiers only. The destination requalifies the
    /// record and immutable change against its current model generation.
    @discardableResult
    func requestCatalogConflictReview(remoteID: UUID, changeID: String, presentationID: String?) -> Bool {
        guard let presentationID, presentationID == self.presentationID,
              scope != nil, localAccessAdmitted, !changeID.isEmpty else { return false }
        values.catalogConflictReviewRequest = CatalogConflictReviewRequest(
            id: UUID(), remoteID: remoteID, changeID: changeID)
        values.selectedTab = 1
        objectWillChange.send()
        NotificationCenter.default.post(name: .openDatabaseTabRequested, object: nil)
        return true
    }

    func catalogConflictReviewRequest(presentationID: String?) -> CatalogConflictReviewRequest? {
        guard let presentationID, presentationID == self.presentationID, scope != nil, localAccessAdmitted else { return nil }
        return values.catalogConflictReviewRequest
    }

    func clearCatalogConflictReviewRequest(id: UUID, presentationID: String?) {
        guard let presentationID, presentationID == self.presentationID,
              scope != nil, localAccessAdmitted, values.catalogConflictReviewRequest?.id == id else { return }
        values.catalogConflictReviewRequest = nil
        objectWillChange.send()
    }

    /// Called after the guarded writer has committed and released its lease.
    func recordSavedProduct(_ receipt: LocalProductSaveReceipt, presentationID: String?) {
        guard presentationID == self.presentationID, localAccessAdmitted, let scope,
              scope.accountHash == receipt.accountHash, scope.storeIdentity == receipt.storeIdentity,
              scope.shopID == receipt.shopID, scope.deviceIdentityHash == receipt.deviceIdentityHash else { return }
        values.savedProduct = receipt
        objectWillChange.send()
    }

    func editor(presentationID: String?, remoteID: UUID?, barcode: String) -> EditorDraft? {
        guard let presentationID, presentationID == self.presentationID, scope != nil, localAccessAdmitted,
              let editor = values.editor,
              editor.remoteID.map({ $0 == remoteID }) ?? (editor.originalBarcode == barcode) else { return nil }
        return editor
    }
}

private struct LocalRootPresentationStateKey: EnvironmentKey {
    static let defaultValue: LocalRootPresentationState? = nil
}

/// UI invalidation only: the actual access predicates still reread authority.
@MainActor
final class LocalAuthorizationRevisionState: ObservableObject {
    @Published private(set) var revision: Int

    init(defaults: UserDefaults = .standard) {
        revision = defaults.integer(forKey: SelectedShopStore.localAuthorizationRevisionKey)
    }

    // This value-only observer needs no actor work during destruction. UIKit
    // may release it outside a Swift task after a hosting transaction commits.
    nonisolated deinit {}

    func observe(_ revision: Int) {
        guard revision != self.revision else { return }
        self.revision = revision
    }
}

/// Keep AppStorage's existing observation in a small leaf, so unrelated defaults
/// notifications cannot reevaluate the whole business root with the same value.
struct LocalAuthorizationRevisionObservation: View {
    @AppStorage(SelectedShopStore.localAuthorizationRevisionKey) private var revision = 0
    let state: LocalAuthorizationRevisionState

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: revision, initial: true) { _, value in state.observe(value) }
    }
}

/// A displayed root remains current only for its originally admitted container.
/// Stable value equality avoids invalidating the environment on every root
/// reconstruction. Weak references retain the original retirement semantics.
nonisolated final class LocalModelGenerationFence: Equatable {
    private let requiresMatch: Bool
    private weak var controller: SyncStoreGenerationController?
    private weak var displayedContainer: ModelContainer?

    static let unrestricted = LocalModelGenerationFence()

    private init() {
        requiresMatch = false
    }

    init(controller: SyncStoreGenerationController, displayedContainer: ModelContainer) {
        requiresMatch = true
        self.controller = controller
        self.displayedContainer = displayedContainer
    }

    static func == (lhs: LocalModelGenerationFence, rhs: LocalModelGenerationFence) -> Bool {
        lhs.requiresMatch == rhs.requiresMatch
            && lhs.controller === rhs.controller
            && lhs.displayedContainer === rhs.displayedContainer
    }

    func matches(controller: SyncStoreGenerationController, displayedContainer: ModelContainer) -> Bool {
        requiresMatch && self.controller === controller && self.displayedContainer === displayedContainer
    }

    @MainActor func admits(controller: SyncStoreGenerationController, displayedContainer: ModelContainer) -> Bool {
        guard controller.modelContainer === displayedContainer else { return false }
        return !requiresMatch || matches(controller: controller, displayedContainer: displayedContainer)
    }

    @MainActor func callAsFunction() -> Bool {
        guard requiresMatch else { return true }
        guard let controller, let displayedContainer else { return false }
        return controller.modelContainer === displayedContainer
    }
}

/// Environment identity follows the actual authority inputs. Every call still
/// reads the live owner, binding and physical proof; permission is never cached.
nonisolated final class LocalBusinessAccessGate: Equatable {
    struct Revision: Equatable {
        let ownerUserID: UUID?
        let authorizationRevision: Int
        let bodyQualificationRevision: Int
        let scopeLeaseGeneration: UInt64
        let manifest: SyncStoreGenerationManifest?
        let shopContext: ShopContext
    }

    private let requiresMatch: Bool
    private let generationFence: LocalModelGenerationFence?
    private weak var controller: SyncStoreGenerationController?
    private weak var displayedContainer: ModelContainer?
    private weak var authViewModel: SupabaseAuthViewModel?
    private weak var authorizationState: LocalAuthorizationRevisionState?
    private let revision: Revision?

    static let unrestricted = LocalBusinessAccessGate()

    private init() {
        requiresMatch = false
        generationFence = nil
        revision = nil
    }

    init(fence: LocalModelGenerationFence, controller: SyncStoreGenerationController,
         displayedContainer: ModelContainer, authViewModel: SupabaseAuthViewModel,
         authorizationState: LocalAuthorizationRevisionState, revision: Revision) {
        requiresMatch = true
        generationFence = fence
        self.controller = controller
        self.displayedContainer = displayedContainer
        self.authViewModel = authViewModel
        self.authorizationState = authorizationState
        self.revision = revision
    }

    static func == (lhs: LocalBusinessAccessGate, rhs: LocalBusinessAccessGate) -> Bool {
        lhs === rhs
    }

    func matches(fence: LocalModelGenerationFence, controller: SyncStoreGenerationController,
                 displayedContainer: ModelContainer, authViewModel: SupabaseAuthViewModel,
                 authorizationState: LocalAuthorizationRevisionState, revision: Revision) -> Bool {
        requiresMatch && generationFence === fence && self.controller === controller
            && self.displayedContainer === displayedContainer && self.authViewModel === authViewModel
            && self.authorizationState === authorizationState && self.revision == revision
    }

    @MainActor func callAsFunction(_ domain: Task126LocalReadDomain) -> Bool {
        guard requiresMatch else { return true }
        #if DEBUG
        let cachedCost = Task144RootObservation.beginCachedCatalogSynchronousCost()
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("content-can-read", startedAt: cachedCost) }
        #endif
        guard let generationFence, let controller, let displayedContainer, let authViewModel,
              generationFence.admits(controller: controller, displayedContainer: displayedContainer) else { return false }
        let owner = authViewModel.localMutationOwnerUserID
        if domain != .priceHistory, controller.permitsScopedEmptyRoot(ownerUserID: owner) {
            return true
        }
        return Task126OwnerStoreGate.permitsSameScopeLocalRead(
            domain, modelContainer: displayedContainer, ownerUserID: owner)
    }

    @MainActor func callAsFunction() -> Bool {
        guard requiresMatch else { return true }
        #if DEBUG
        let cachedCost = Task144RootObservation.beginCachedCatalogSynchronousCost()
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("content-can-write", startedAt: cachedCost) }
        #endif
        guard let generationFence, let controller, let displayedContainer, let authViewModel,
              generationFence.admits(controller: controller, displayedContainer: displayedContainer),
              !hidesBusinessDataForPendingRecovery else { return false }
        guard controller.activeManifest != nil else { return true }
        guard let owner = authViewModel.localMutationOwnerUserID else { return false }
        return SelectedShopStore().selectedShop(accountHash: AccountBindingStore.accountHash(for: owner))?.canWrite == true
    }

    @MainActor var hidesBusinessDataForPendingRecovery: Bool {
        guard requiresMatch else { return false }
        guard let generationFence, let controller, let displayedContainer, let authViewModel, let authorizationState,
              generationFence.admits(controller: controller, displayedContainer: displayedContainer) else { return true }
        #if DEBUG
        let cachedCost = Task144RootObservation.beginCachedCatalogSynchronousCost()
        defer { Task144RootObservation.finishCachedCatalogSynchronousCost("content-privacy-choice", startedAt: cachedCost) }
        #endif
        #if DEBUG
        if Task144RootObservation.enabled {
            return observeTask144RootPrivacyChoice(controller: controller, displayedContainer: displayedContainer,
                authViewModel: authViewModel, authorizationState: authorizationState)
        }
        #endif
        _ = authorizationState.revision
        // The active generation gate validates the selected shop, durable
        // device identity and explicit denial together under the same lease.
        if controller.activeManifest != nil {
            return !Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: displayedContainer,
                ownerUserID: authViewModel.localMutationOwnerUserID
            )
        }
        if let owner = authViewModel.localMutationOwnerUserID,
           let shop = SelectedShopStore().selectedShop(accountHash: AccountBindingStore.accountHash(for: owner)),
           let device = try? DeviceInstallIDStore().requireDeviceInstallID(),
           SelectedShopStore().hasConfirmedDeviceDenial(accountHash: AccountBindingStore.accountHash(for: owner),
             shopID: shop.shopID, deviceIdentityHash: DeviceInstallIDStore.identityHash(for: device)) {
            return true
        }
        if controller.permitsScopedEmptyRoot(ownerUserID: authViewModel.localMutationOwnerUserID) {
            return false
        }
        return !Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: displayedContainer,
                ownerUserID: authViewModel.localMutationOwnerUserID
            )
    }

    #if DEBUG
    @MainActor private func observeTask144RootPrivacyChoice(controller: SyncStoreGenerationController,
            displayedContainer: ModelContainer, authViewModel: SupabaseAuthViewModel,
            authorizationState: LocalAuthorizationRevisionState) -> Bool {
        let observation = Task144RootObservation.Evaluation("root-privacy", callsite: "ContentView.hidesBusinessDataForPendingRecovery")
        var hidden = false
        var branch = "NOT_SELECTED"
        defer { observation.finish(hidden, branch: branch, firstFalseLabel: "first-false-branch-condition") }
        _ = authorizationState.revision
        if observation.check(controller.activeManifest != nil, "active-manifest-present") {
            branch = "active-local-access"
            hidden = !observation.check(Task126OwnerStoreGate.permitsSameScopeLocalAccess(
                modelContainer: displayedContainer,
                ownerUserID: authViewModel.localMutationOwnerUserID), "existing-local-access")
            return hidden
        }
        if let owner = observation.optional(authViewModel.localMutationOwnerUserID, "owner"),
           let shop = observation.optional(SelectedShopStore().selectedShop(accountHash: AccountBindingStore.accountHash(for: owner)), "selected-shop"),
           let device = observation.attempt("device", { try DeviceInstallIDStore().requireDeviceInstallID() }),
           observation.check(SelectedShopStore().hasConfirmedDeviceDenial(accountHash: AccountBindingStore.accountHash(for: owner),
             shopID: shop.shopID, deviceIdentityHash: DeviceInstallIDStore.identityHash(for: device)), "confirmed-denial") {
            branch = "confirmed-device-denial"; hidden = true
            return true
        }
        if observation.check(controller.permitsScopedEmptyRoot(
            ownerUserID: authViewModel.localMutationOwnerUserID), "scoped-empty-admitted") {
            branch = "scoped-empty"; hidden = false
            return false
        }
        branch = "unqualified-local-access"
        hidden = !observation.check(Task126OwnerStoreGate.permitsSameScopeLocalAccess(
            modelContainer: displayedContainer,
            ownerUserID: authViewModel.localMutationOwnerUserID), "fallback-local-access")
        return hidden
    }
    #endif

}

private struct LocalModelGenerationFenceKey: EnvironmentKey {
    static let defaultValue = LocalModelGenerationFence.unrestricted
}

private struct LocalBusinessReadGateKey: EnvironmentKey {
    static let defaultValue = LocalBusinessAccessGate.unrestricted
}

private struct LocalBusinessWriteGateKey: EnvironmentKey {
    static let defaultValue = LocalBusinessAccessGate.unrestricted
}

extension EnvironmentValues {
    var localRootPresentationState: LocalRootPresentationState? {
        get { self[LocalRootPresentationStateKey.self] }
        set { self[LocalRootPresentationStateKey.self] = newValue }
    }
    var localModelGenerationIsCurrent: LocalModelGenerationFence {
        get { self[LocalModelGenerationFenceKey.self] }
        set { self[LocalModelGenerationFenceKey.self] = newValue }
    }

    var localBusinessReadIsAllowed: LocalBusinessAccessGate {
        get { self[LocalBusinessReadGateKey.self] }
        set { self[LocalBusinessReadGateKey.self] = newValue }
    }

    var localBusinessWriteIsAllowed: LocalBusinessAccessGate {
        get { self[LocalBusinessWriteGateKey.self] }
        set { self[LocalBusinessWriteGateKey.self] = newValue }
    }
}
