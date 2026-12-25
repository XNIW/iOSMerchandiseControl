import Combine
import Foundation
import Supabase

nonisolated struct LinkedShop: Identifiable, Codable, Equatable, Sendable {
    let shopID: UUID
    let code: String?
    let name: String
    let role: String
    let status: String
    let selectable: Bool
    let canWrite: Bool

    var id: UUID { shopID }

    init(
        shopID: UUID,
        code: String?,
        name: String,
        role: String,
        status: String,
        selectable: Bool,
        canWrite: Bool
    ) {
        self.shopID = shopID
        self.code = Self.normalizedOptional(code)
        self.name = Self.normalized(name).isEmpty
            ? Self.normalizedOptional(code) ?? shopID.uuidString.lowercased()
            : Self.normalized(name)
        self.role = Self.normalized(role).isEmpty ? "member" : Self.normalized(role)
        self.status = Self.normalized(status).isEmpty ? "active" : Self.normalized(status)
        self.selectable = selectable
        self.canWrite = canWrite
    }

    var isValidSelection: Bool {
        selectable && !Self.blockedStatuses.contains(status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static let blockedStatuses: Set<String> = [
        "blocked",
        "deleted",
        "disabled",
        "inactive",
        "revoked",
        "suspended"
    ]

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedOptional(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = normalized(value)
        return trimmed.isEmpty ? nil : trimmed
    }
}

nonisolated struct SelectedShop: Codable, Equatable, Sendable {
    let shopID: UUID
    let code: String?
    let name: String
    let role: String
    let status: String
    let selectable: Bool
    let canWrite: Bool
    let selectedAt: Date

    init(
        shopID: UUID,
        code: String?,
        name: String,
        role: String,
        status: String,
        selectable: Bool,
        canWrite: Bool,
        selectedAt: Date = Date()
    ) {
        self.shopID = shopID
        self.code = code
        self.name = name
        self.role = role
        self.status = status
        self.selectable = selectable
        self.canWrite = canWrite
        self.selectedAt = selectedAt
    }

    init(linkedShop: LinkedShop, selectedAt: Date = Date()) {
        self.init(
            shopID: linkedShop.shopID,
            code: linkedShop.code,
            name: linkedShop.name,
            role: linkedShop.role,
            status: linkedShop.status,
            selectable: linkedShop.selectable,
            canWrite: linkedShop.canWrite,
            selectedAt: selectedAt
        )
    }

    var localStoreIdentity: LocalStoreIdentity {
        LocalStoreIdentity(rawValue: shopID.uuidString.lowercased())
    }
}

nonisolated struct ShopContext: Equatable, Sendable {
    let accountHash: String?
    let linkedShops: [LinkedShop]
    let selectedShop: SelectedShop?
    let syncAllowed: Bool
    let errorMessage: String?

    static let legacy = ShopContext(accountHash: nil, linkedShops: [], selectedShop: nil)

    init(
        accountHash: String?,
        linkedShops: [LinkedShop],
        selectedShop: SelectedShop?,
        syncAllowed: Bool = true,
        errorMessage: String? = nil
    ) {
        self.accountHash = accountHash
        self.linkedShops = linkedShops
        self.selectedShop = selectedShop
        self.syncAllowed = syncAllowed
        self.errorMessage = errorMessage
    }

    var activeShopID: UUID? {
        selectedShop?.shopID
    }

    var validLinkedShops: [LinkedShop] {
        linkedShops.filter(\.isValidSelection)
    }

    var isLegacy: Bool {
        selectedShop == nil
    }

    var localStoreIdentity: LocalStoreIdentity {
        selectedShop?.localStoreIdentity ?? .anonymous
    }

    func blocked(message: String?) -> ShopContext {
        ShopContext(
            accountHash: accountHash,
            linkedShops: linkedShops,
            selectedShop: selectedShop,
            syncAllowed: false,
            errorMessage: message
        )
    }

    static func blocked(accountHash: String, message: String?) -> ShopContext {
        ShopContext(
            accountHash: accountHash,
            linkedShops: [],
            selectedShop: nil,
            syncAllowed: false,
            errorMessage: message
        )
    }
}

nonisolated struct ShopContextResolution: Equatable, Sendable {
    let context: ShopContext
    let selectedShopToPersist: SelectedShop?
}

nonisolated enum ShopContextResolver {
    static func resolve(
        accountHash: String,
        linkedShops: [LinkedShop],
        persistedSelection: SelectedShop?,
        now: Date = Date()
    ) -> ShopContextResolution {
        let normalizedLinkedShops = linkedShops.sorted { lhs, rhs in
            let left = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if left != .orderedSame { return left == .orderedAscending }
            return lhs.shopID.uuidString < rhs.shopID.uuidString
        }
        let selectable = normalizedLinkedShops.filter(\.isValidSelection)
        guard !selectable.isEmpty else {
            return ShopContextResolution(
                context: ShopContext(
                    accountHash: accountHash,
                    linkedShops: normalizedLinkedShops,
                    selectedShop: nil,
                    syncAllowed: false
                ),
                selectedShopToPersist: nil
            )
        }

        let selectedLinkedShop: LinkedShop
        if let persistedSelection,
           let restored = selectable.first(where: { $0.shopID == persistedSelection.shopID }) {
            selectedLinkedShop = restored
        } else if selectable.count == 1 {
            selectedLinkedShop = selectable[0]
        } else {
            return ShopContextResolution(
                context: ShopContext(
                    accountHash: accountHash,
                    linkedShops: normalizedLinkedShops,
                    selectedShop: nil,
                    syncAllowed: false
                ),
                selectedShopToPersist: nil
            )
        }

        let selected = SelectedShop(linkedShop: selectedLinkedShop, selectedAt: now)
        return ShopContextResolution(
            context: ShopContext(accountHash: accountHash, linkedShops: normalizedLinkedShops, selectedShop: selected),
            selectedShopToPersist: selected
        )
    }
}

nonisolated struct InventoryHomeShopContextPresentation: Equatable, Sendable {
    let shopName: String?
    let showsSwitcher: Bool
    let activeShopID: UUID?

    static func make(context: ShopContext) -> InventoryHomeShopContextPresentation {
        guard let selectedShop = context.selectedShop else {
            return InventoryHomeShopContextPresentation(shopName: nil, showsSwitcher: false, activeShopID: nil)
        }
        return InventoryHomeShopContextPresentation(
            shopName: selectedShop.name,
            showsSwitcher: context.validLinkedShops.count > 1,
            activeShopID: selectedShop.shopID
        )
    }
}

nonisolated final class SelectedShopStore: @unchecked Sendable {
    static let localAuthorizationRevisionKey = "mobile.shopContext.localAuthorization.revision.v1"
    private let defaults: UserDefaults
    private let keyPrefix: String
    private let activeAccountKey: String
    private let resolutionKeyPrefix: String

    init(
        defaults: UserDefaults = .standard,
        keyPrefix: String = "mobile.shopContext.selected.v1",
        activeAccountKey: String = "mobile.shopContext.activeAccountHash.v1",
        resolutionKeyPrefix: String = "mobile.shopContext.resolved.v1"
    ) {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
        self.activeAccountKey = activeAccountKey
        self.resolutionKeyPrefix = resolutionKeyPrefix
    }

    func noteActiveAccount(_ accountHash: String?) {
        let previous = defaults.string(forKey: activeAccountKey)
        guard previous != accountHash else { return }
        Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
            if let accountHash {
                defaults.set(accountHash, forKey: activeAccountKey)
            } else {
                defaults.removeObject(forKey: activeAccountKey)
            }
        }
    }

    func selectedShopData(accountHash: String) -> Data? {
        defaults.data(forKey: key(accountHash: accountHash))
    }

    static func decodeSelectedShopData(_ data: Data?) -> SelectedShop? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(SelectedShop.self, from: data)
    }

    func selectedShop(accountHash: String) -> SelectedShop? {
        Self.decodeSelectedShopData(selectedShopData(accountHash: accountHash))
    }

    func readSelectionStamp(accountHash: String) -> String? {
        defaults.string(forKey: selectionStampKey(accountHash: accountHash))
    }

    var localAuthorizationRevision: Int { defaults.integer(forKey: Self.localAuthorizationRevisionKey) }

    private func selectionStampKey(accountHash: String) -> String {
        key(accountHash: accountHash) + ".selectionStamp"
    }

    @discardableResult
    func save(_ selectedShop: SelectedShop, accountHash: String, resolutionReady: Bool = true) -> Bool {
        guard let data = try? JSONEncoder().encode(selectedShop) else { return false }
        Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
            let previous = self.selectedShop(accountHash: accountHash)
            if previous?.shopID != selectedShop.shopID || previous?.selectable != selectedShop.selectable
                || previous?.status != selectedShop.status || previous?.canWrite != selectedShop.canWrite
                || previous?.role != selectedShop.role {
                defaults.set(UUID().uuidString, forKey: selectionStampKey(accountHash: accountHash))
            }
            defaults.set(data, forKey: key(accountHash: accountHash))
            if resolutionReady {
                defaults.set(true, forKey: resolutionKey(accountHash: accountHash))
            } else {
                defaults.removeObject(forKey: resolutionKey(accountHash: accountHash))
            }
        }
        return self.selectedShop(accountHash: accountHash) == selectedShop
            && isResolutionReady(accountHash: accountHash) == resolutionReady
    }

    @discardableResult
    func clear(accountHash: String) -> Bool {
        Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
            if defaults.data(forKey: key(accountHash: accountHash)) != nil {
                defaults.set(UUID().uuidString, forKey: selectionStampKey(accountHash: accountHash))
            }
            defaults.removeObject(forKey: key(accountHash: accountHash))
            defaults.removeObject(forKey: resolutionKey(accountHash: accountHash))
        }
        return selectedShop(accountHash: accountHash) == nil
            && !isResolutionReady(accountHash: accountHash)
    }

    func isResolutionReady(accountHash: String) -> Bool {
        defaults.bool(forKey: resolutionKey(accountHash: accountHash))
    }

    func hasConfirmedDeviceDenial(accountHash: String, shopID: UUID, deviceIdentityHash: String) -> Bool {
        defaults.bool(forKey: localDeviceDenialKey(accountHash: accountHash, shopID: shopID,
            deviceIdentityHash: deviceIdentityHash))
    }

    /// Membership refresh cannot erase a device refusal. Only a successful
    /// fresh device status for this exact owner/shop/install can restore it.
    @discardableResult
    func recordDeviceAuthorization(
        _ snapshot: ShopDeviceAuthorizationSnapshot, ownerUserID: UUID,
        shopID: UUID, deviceIdentityHash: String
    ) -> Bool {
        let denied: Bool
        switch snapshot.status {
        case "retired", "suspended", "revoked", "disabled", "blocked": denied = true
        case "active" where snapshot.canWrite: denied = false
        default: return false // Expiry, refresh and network failure do not revoke local access.
        }
        return setDeviceDenial(denied, ownerUserID: ownerUserID, shopID: shopID, deviceIdentityHash: deviceIdentityHash)
    }

    func blockCatalogAccess(owner: UUID, shop: UUID, device: String) {
        _ = setDeviceDenial(true, ownerUserID: owner, shopID: shop,
                            deviceIdentityHash: DeviceInstallIDStore.identityHash(for: device))
    }

    private func setDeviceDenial(_ denied: Bool, ownerUserID: UUID, shopID: UUID,
                                 deviceIdentityHash: String) -> Bool {
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let key = localDeviceDenialKey(accountHash: accountHash, shopID: shopID,
            deviceIdentityHash: deviceIdentityHash)
        guard defaults.bool(forKey: key) != denied else { return false }
        return Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
            guard defaults.string(forKey: activeAccountKey) == accountHash,
                  let selected = selectedShop(accountHash: accountHash), selected.shopID == shopID,
                  let binding = AccountBindingStore(defaults: defaults).currentBinding,
                  binding.accountHash == accountHash, binding.storeIdentity == selected.localStoreIdentity,
                  let device = try? DeviceInstallIDStore(defaults: defaults).requireDeviceInstallID(),
                  DeviceInstallIDStore.identityHash(for: device) == deviceIdentityHash else { return false }
            if denied { defaults.set(true, forKey: key) } else { defaults.removeObject(forKey: key) }
            defaults.set(defaults.integer(forKey: Self.localAuthorizationRevisionKey) &+ 1,
                forKey: Self.localAuthorizationRevisionKey)
            return defaults.bool(forKey: key) == denied
        }
    }

    private func localDeviceDenialKey(accountHash: String, shopID: UUID, deviceIdentityHash: String) -> String {
        "mobile.shopContext.localDeviceDenied.v1.\(accountHash).\(shopID.uuidString.lowercased()).\(deviceIdentityHash)"
    }

    @discardableResult
    func markResolutionReady(accountHash: String) -> Bool {
        guard !isResolutionReady(accountHash: accountHash) else { return true }
        Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
            defaults.set(true, forKey: resolutionKey(accountHash: accountHash))
        }
        return isResolutionReady(accountHash: accountHash)
    }

    func markResolutionUnresolved(accountHash: String) {
        guard isResolutionReady(accountHash: accountHash) else {
            defaults.removeObject(forKey: resolutionKey(accountHash: accountHash))
            return
        }
        Task126OwnerStoreGate.withAutomaticScopeLeaseInvalidated {
            defaults.removeObject(forKey: resolutionKey(accountHash: accountHash))
        }
    }

    func selectedShopID(ownerUserID: UUID) -> UUID? {
        selectedShop(accountHash: AccountBindingStore.accountHash(for: ownerUserID))?.shopID
    }

    func selectedShopID(ownerUserIDString: String) -> UUID? {
        guard let ownerUserID = UUID(uuidString: ownerUserIDString) else { return nil }
        return selectedShopID(ownerUserID: ownerUserID)
    }

    func localStoreIdentity(ownerUserID: UUID) -> LocalStoreIdentity {
        selectedShop(accountHash: AccountBindingStore.accountHash(for: ownerUserID))?.localStoreIdentity ?? .anonymous
    }

    func localStoreIdentity(ownerUserIDString: String) -> LocalStoreIdentity {
        guard let ownerUserID = UUID(uuidString: ownerUserIDString) else { return .anonymous }
        return localStoreIdentity(ownerUserID: ownerUserID)
    }

    private func key(accountHash: String) -> String {
        "\(keyPrefix).account.\(accountHash)"
    }

    private func resolutionKey(accountHash: String) -> String {
        "\(resolutionKeyPrefix).account.\(accountHash)"
    }
}

nonisolated enum ShopContextSelection {
    static func selectedShopID(ownerUserID: UUID, defaults: UserDefaults = .standard) -> UUID? {
        SelectedShopStore(defaults: defaults).selectedShopID(ownerUserID: ownerUserID)
    }

    static func selectedShopID(ownerUserIDString: String, defaults: UserDefaults = .standard) -> UUID? {
        SelectedShopStore(defaults: defaults).selectedShopID(ownerUserIDString: ownerUserIDString)
    }

    static func localStoreIdentity(ownerUserID: UUID, defaults: UserDefaults = .standard) -> LocalStoreIdentity {
        SelectedShopStore(defaults: defaults).localStoreIdentity(ownerUserID: ownerUserID)
    }

    static func localStoreIdentity(ownerUserIDString: String, defaults: UserDefaults = .standard) -> LocalStoreIdentity {
        SelectedShopStore(defaults: defaults).localStoreIdentity(ownerUserIDString: ownerUserIDString)
    }
}

protocol LinkedShopFetching: Sendable {
    func fetchLinkedShops() async throws -> [LinkedShop]
}

nonisolated struct EmptyLinkedShopFetcher: LinkedShopFetching {
    func fetchLinkedShops() async throws -> [LinkedShop] {
        []
    }
}

actor MobileLinkedShopService: LinkedShopFetching {
    private let remote: SupabaseTransportClient

    init(remote: SupabaseTransportClient) {
        self.remote = remote
    }

    func fetchLinkedShops() async throws -> [LinkedShop] {
        _ = try await remote.authenticatedUserID()
        let client = await remote.client()
        do {
            let response = try await client
                .rpc("mobile_linked_shops")
                .execute()
            return try MobileLinkedShopRPCDecoder.decode(response.data)
        } catch let error as DecodingError {
            throw await remote.mapDecodingError(error)
        } catch let error as PostgrestError {
            throw await remote.mapPostgrestError(error)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            // Preserve the typed distinction between cancellation, unavailable
            // transport and permanent failure before the legacy wrapper loses it.
            throw AutomaticSyncFailure.classify(error)
        } catch {
            throw SupabaseTransportClientError.unknown(message: String(describing: error))
        }
    }
}

nonisolated enum MobileLinkedShopRPCDecoder {
    enum DecodeError: Error, Equatable {
        case rpcFailed(code: String)
    }

    static func decode(_ data: Data, decoder: JSONDecoder = JSONDecoder()) throws -> [LinkedShop] {
        do {
            let response = try decoder.decode(MobileLinkedShopRPCResponse.self, from: data)
            guard response.ok else { throw DecodeError.rpcFailed(code: response.code) }
            return response.shops.map(\.linkedShop)
        } catch let responseError as DecodingError {
            do {
                return try decoder.decode([MobileLinkedShopRPCRow].self, from: data).map(\.linkedShop)
            } catch {
                throw responseError
            }
        }
    }
}

nonisolated private struct MobileLinkedShopRPCResponse: Decodable, Sendable {
    let ok: Bool
    let code: String
    let shops: [MobileLinkedShopRPCRow]

    enum CodingKeys: String, CodingKey {
        case ok
        case code
        case shops
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        code = try container.decodeIfPresent(String.self, forKey: .code) ?? "unknown"
        shops = try container.decodeIfPresent([MobileLinkedShopRPCRow].self, forKey: .shops) ?? []
    }
}

nonisolated private struct MobileLinkedShopRPCRow: Decodable, Sendable {
    let linkedShop: LinkedShop

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        let shopID = try container.decodeUUID(aliases: ["shop_id", "shopID", "id"])
        let code = container.decodeOptionalString(aliases: ["code", "shop_code", "shopCode"])
        let name = container.decodeOptionalString(aliases: ["name", "shop_name", "shopName", "display_name"])
            ?? code
            ?? shopID.uuidString.lowercased()
        let role = container.decodeOptionalString(aliases: ["role_key", "role", "member_role", "access_role"]) ?? "member"
        let status = container.decodeOptionalString(aliases: ["status", "shop_status", "mapping_state"]) ?? "active"
        let selectable = container.decodeOptionalBool(aliases: ["selectable", "can_select", "canSelect"])
            ?? !["revoked", "suspended", "disabled", "inactive"].contains(status.lowercased())
        let canWrite = container.decodeOptionalBool(aliases: ["can_write", "canWrite", "write_enabled"])
            ?? ["owner", "admin", "manager", "editor"].contains(role.lowercased())
        linkedShop = LinkedShop(
            shopID: shopID,
            code: code,
            name: name,
            role: role,
            status: status,
            selectable: selectable,
            canWrite: canWrite
        )
    }
}

nonisolated private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = "\(intValue)"
        self.intValue = intValue
    }
}

private extension KeyedDecodingContainer where Key == DynamicCodingKey {
    nonisolated func decodeUUID(aliases: [String]) throws -> UUID {
        for alias in aliases {
            guard let key = DynamicCodingKey(stringValue: alias),
                  contains(key) else { continue }
            if let uuid = try? decode(UUID.self, forKey: key) {
                return uuid
            }
            if let string = try? decode(String.self, forKey: key),
               let uuid = UUID(uuidString: string.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return uuid
            }
        }
        throw DecodingError.keyNotFound(
            DynamicCodingKey(stringValue: aliases.first ?? "shop_id")!,
            DecodingError.Context(codingPath: codingPath, debugDescription: "Missing shop id.")
        )
    }

    nonisolated func decodeOptionalString(aliases: [String]) -> String? {
        for alias in aliases {
            guard let key = DynamicCodingKey(stringValue: alias),
                  contains(key),
                  let value = try? decodeIfPresent(String.self, forKey: key) else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    nonisolated func decodeOptionalBool(aliases: [String]) -> Bool? {
        for alias in aliases {
            guard let key = DynamicCodingKey(stringValue: alias), contains(key) else { continue }
            if let value = try? decodeIfPresent(Bool.self, forKey: key) {
                return value
            }
            if let value = try? decodeIfPresent(Int.self, forKey: key) {
                return value != 0
            }
            if let value = try? decodeIfPresent(String.self, forKey: key) {
                switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "1", "true", "yes", "y":
                    return true
                case "0", "false", "no", "n":
                    return false
                default:
                    break
                }
            }
        }
        return nil
    }
}

@MainActor
final class ShopContextStore: ObservableObject {
    @Published private(set) var context: ShopContext

    private let fetcher: any LinkedShopFetching
    private let selectedStore: SelectedShopStore
    private let accountBindingStore: AccountBindingStore
    private let now: () -> Date
    private var refreshGeneration = 0
    // A tap on the previous list expresses intent only. Apply it against
    // fresh membership from the same refresh, never against stale rights.
    private var resolvingMembership = false
    private var requestedShopID: UUID?
    private struct TransientDiscoveryRetry {
        let ownerUserID: UUID
        let selection: SelectedShop
        let selectionStamp: String?
        let authorizationRevision: Int
        let binding: AccountBinding?
        let journal: AccountRecoveryJournalSnapshot?
        var notBefore: Date?
        var remainingAttempts: Int
    }
    // One finite window per real network/foreground opportunity; the existing
    // 30-second safety poll must not issue unbounded discovery retries.
    private static let maximumDiscoveryAttempts = 3
    private var transientDiscoveryRetry: TransientDiscoveryRetry?
    private struct InFlightDiscoveryRetry {
        let scope: TransientDiscoveryRetry
        let generation: Int
        var renewRequested = false
    }
    private var inFlightDiscoveryRetry: InFlightDiscoveryRetry?

    init(
        fetcher: any LinkedShopFetching = EmptyLinkedShopFetcher(),
        selectedStore: SelectedShopStore = SelectedShopStore(),
        accountBindingStore: AccountBindingStore = AccountBindingStore(),
        now: @escaping () -> Date = Date.init
    ) {
        self.fetcher = fetcher
        self.selectedStore = selectedStore
        self.accountBindingStore = accountBindingStore
        self.now = now
        self.context = .legacy
    }

    /// A preview refusal is authoritative for the dispatched owner, device and selection only.
    func rejectCatalogAccess(_ scope: CatalogPreview.Scope) {
        let hash = AccountBindingStore.accountHash(for: scope.owner)
        guard selectedStore.selectedShop(accountHash: hash)?.shopID == scope.shop,
              selectedStore.readSelectionStamp(accountHash: hash) == scope.stamp,
              selectedStore.localAuthorizationRevision == scope.revision,
              DeviceInstallIDStore().lastKnownDeviceInstallID == scope.device else { return }
        refreshGeneration &+= 1
        transientDiscoveryRetry = nil
        inFlightDiscoveryRetry = nil
        resolvingMembership = false
        requestedShopID = nil
        selectedStore.blockCatalogAccess(owner: scope.owner, shop: scope.shop, device: scope.device)
        _ = selectedStore.clear(accountHash: hash)
        context = .blocked(accountHash: hash, message: L("catalog.denied"))
    }

    func refresh(ownerUserID: UUID?) async {
        await refresh(ownerUserID: ownerUserID, retryAdmission: nil)
    }

    private func refresh(ownerUserID: UUID?, retryAdmission: (@MainActor () -> Bool)?,
                         pickerShop: UUID? = nil, pickerIsCurrent: (@MainActor () -> Bool)? = nil) async {
        let previousRetry = transientDiscoveryRetry
        transientDiscoveryRetry = nil
        refreshGeneration &+= 1
        let expectedGeneration = refreshGeneration
        resolvingMembership = true
        requestedShopID = pickerShop
        if let previousRetry, retryAdmission != nil {
            inFlightDiscoveryRetry = InFlightDiscoveryRetry(scope: previousRetry, generation: expectedGeneration)
        } else {
            inFlightDiscoveryRetry = nil
        }
        defer {
            if refreshGeneration == expectedGeneration {
                resolvingMembership = false
                requestedShopID = nil
            }
            if inFlightDiscoveryRetry?.generation == expectedGeneration { inFlightDiscoveryRetry = nil }
        }
        guard let ownerUserID else {
            selectedStore.noteActiveAccount(nil)
            context = .legacy
            return
        }

        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        let persistedSelection = selectedStore.selectedShop(accountHash: accountHash)
        selectedStore.noteActiveAccount(accountHash)
        selectedStore.markResolutionUnresolved(accountHash: accountHash)
        let localSelection = persistedSelection.flatMap {
            accountBindingStore.permitsLocalShopSelection(ownerUserID: ownerUserID, selectedShop: $0) ? $0 : nil
        }
        context = ShopContext(accountHash: accountHash,
            linkedShops: retryAdmission == nil && context.accountHash == accountHash ? context.linkedShops : [],
            selectedShop: localSelection, syncAllowed: false, errorMessage: nil)

        // The current retry must still own its original account and local
        // selection after a suspended RPC; even a late successful response
        // cannot publish a resolution from a canceled or retired root.
        func originalRetryScopeIsCurrent() -> Bool {
            guard let previousRetry else { return false }
            return retryScopeIsCurrent(previousRetry, ownerUserID: ownerUserID)
        }

        func applyingCoalescedRenewal(to retry: TransientDiscoveryRetry) -> TransientDiscoveryRetry {
            guard inFlightDiscoveryRetry?.generation == expectedGeneration,
                  inFlightDiscoveryRetry?.renewRequested == true else { return retry }
            var renewed = retry
            renewed.remainingAttempts = Self.maximumDiscoveryAttempts
            return renewed
        }

        func keepRetryUnresolved() {
            if let previousRetry, originalRetryScopeIsCurrent() {
                transientDiscoveryRetry = applyingCoalescedRenewal(to: previousRetry)
            }
        }

        do {
            let linkedShops = try await fetcher.fetchLinkedShops()
            guard refreshGeneration == expectedGeneration else { return }
            guard pickerIsCurrent?() != false else {
                context = .blocked(accountHash: accountHash, message: nil)
                return
            }
            if let retryAdmission, !retryAdmission() || !originalRetryScopeIsCurrent() {
                keepRetryUnresolved()
                return
            }
            let requested = requestedShopID.flatMap { id in
                linkedShops.first { $0.shopID == id && $0.isValidSelection }
            }.map { SelectedShop(linkedShop: $0, selectedAt: now()) }
            let resolution = ShopContextResolver.resolve(
                accountHash: accountHash,
                linkedShops: linkedShops,
                persistedSelection: requested ?? persistedSelection,
                now: now()
            )
            if retryAdmission != nil, let localSelection {
                // The ordinary resolver may select the only other shop. An
                // automatic retry may only restore the original bound scope.
                guard let restored = resolution.selectedShopToPersist,
                      restored.shopID == localSelection.shopID else {
                    guard selectedStore.clear(accountHash: accountHash) else {
                        context = .blocked(accountHash: accountHash, message: nil)
                        return
                    }
                    context = ShopContext(accountHash: accountHash,
                        linkedShops: resolution.context.linkedShops, selectedShop: nil, syncAllowed: false)
                    return
                }
                if !restored.canWrite {
                    // Persist the real membership downgrade without publishing
                    // online-ready authority, including during the write itself.
                    guard selectedStore.save(restored, accountHash: accountHash, resolutionReady: false) else {
                        context = .blocked(accountHash: accountHash, message: nil)
                        return
                    }
                    context = resolution.context.blocked(message: nil)
                    return
                }
            }
            let persisted: Bool
            if let selectedShop = resolution.selectedShopToPersist {
                persisted = selectedStore.save(selectedShop, accountHash: accountHash)
            } else {
                persisted = selectedStore.clear(accountHash: accountHash)
            }
            guard persisted else {
                context = .blocked(accountHash: accountHash, message: nil)
                return
            }
            context = resolution.context
        } catch {
            guard refreshGeneration == expectedGeneration else { return }
            guard pickerIsCurrent?() != false else {
                context = .blocked(accountHash: accountHash, message: nil)
                return
            }
            if let retryAdmission, !retryAdmission() || !originalRetryScopeIsCurrent() {
                keepRetryUnresolved()
                return
            }
            let restoredSelection: SelectedShop?
            if Self.isConfirmedPermissionRefusal(error) {
                _ = selectedStore.clear(accountHash: accountHash)
                restoredSelection = nil
            } else if let persistedSelection {
                restoredSelection = accountBindingStore.permitsLocalShopSelection(
                    ownerUserID: ownerUserID, selectedShop: persistedSelection
                ) ? persistedSelection : nil
            } else {
                restoredSelection = nil
            }
            let failure = AutomaticSyncFailure.classify(error)
            if let restoredSelection, failure.disposition == .transient {
                if var retry = previousRetry, retryAdmission != nil {
                    retry.notBefore = failure.retryAfterUntil
                    transientDiscoveryRetry = applyingCoalescedRenewal(to: retry)
                } else {
                    transientDiscoveryRetry = TransientDiscoveryRetry(ownerUserID: ownerUserID,
                        selection: restoredSelection, selectionStamp: selectedStore.readSelectionStamp(accountHash: accountHash),
                        authorizationRevision: selectedStore.localAuthorizationRevision,
                        binding: accountBindingStore.currentBinding, journal: accountBindingStore.pendingRecoveryJournal,
                        notBefore: failure.retryAfterUntil, remainingAttempts: Self.maximumDiscoveryAttempts)
                }
            }
            context = ShopContext(accountHash: accountHash, linkedShops: [],
                selectedShop: restoredSelection, syncAllowed: false, errorMessage: error.localizedDescription)
        }
    }

    /// Only retry a failed discovery for the same locally authorized selection.
    /// A successful server discovery is still required before online writes.
    private func retryScopeIsCurrent(_ retry: TransientDiscoveryRetry, ownerUserID: UUID) -> Bool {
        let accountHash = AccountBindingStore.accountHash(for: ownerUserID)
        guard retry.ownerUserID == ownerUserID, context.accountHash == accountHash,
              !context.syncAllowed, !selectedStore.isResolutionReady(accountHash: accountHash),
              context.selectedShop == retry.selection,
              selectedStore.selectedShop(accountHash: accountHash) == retry.selection,
              selectedStore.readSelectionStamp(accountHash: accountHash) == retry.selectionStamp,
              selectedStore.localAuthorizationRevision == retry.authorizationRevision,
              accountBindingStore.currentBinding == retry.binding,
              accountBindingStore.pendingRecoveryJournal == retry.journal else { return false }
        return accountBindingStore.permitsLocalShopSelection(ownerUserID: ownerUserID, selectedShop: retry.selection)
    }

    func needsTransientDiscoveryRetry(ownerUserID: UUID) -> Bool {
        guard let retry = transientDiscoveryRetry, retry.remainingAttempts > 0,
              retry.notBefore.map({ now() >= $0 }) ?? true else { return false }
        return retryScopeIsCurrent(retry, ownerUserID: ownerUserID)
    }

    func renewTransientDiscoveryBudget(ownerUserID: UUID) {
        if var retry = transientDiscoveryRetry, retryScopeIsCurrent(retry, ownerUserID: ownerUserID) {
            retry.remainingAttempts = Self.maximumDiscoveryAttempts
            transientDiscoveryRetry = retry
        } else if var inFlight = inFlightDiscoveryRetry, inFlight.generation == refreshGeneration,
                  retryScopeIsCurrent(inFlight.scope, ownerUserID: ownerUserID) {
            // Do not lose a real reconnect while the finite window's final
            // request is suspended. Coalesce one renewal, never a second RPC.
            inFlight.renewRequested = true
            inFlightDiscoveryRetry = inFlight
        }
    }

    func retryTransientDiscoveryIfNeeded(ownerUserID: UUID,
        isStillAdmitted: @escaping @MainActor () -> Bool = { true }) async {
        guard !Task.isCancelled, isStillAdmitted(),
              needsTransientDiscoveryRetry(ownerUserID: ownerUserID), var retry = transientDiscoveryRetry else { return }
        // Decrement before suspension. refresh clears the marker synchronously,
        // so overlapping real opportunities cannot start another discovery.
        retry.remainingAttempts -= 1
        transientDiscoveryRetry = retry
        await refresh(ownerUserID: ownerUserID, retryAdmission: {
            !Task.isCancelled && isStillAdmitted()
        })
    }

    private static func isConfirmedPermissionRefusal(_ error: Error) -> Bool {
        guard let transportError = error as? SupabaseTransportClientError else { return false }
        switch transportError {
        case .permissionDeniedOrRLS:
            return true
        case .networkError(let statusCode, _):
            // An expired access token can produce 401 while refresh is still
            // pending. Only an explicit permission refusal revokes this cache.
            return statusCode == 403
        default:
            return false
        }
    }

    /// An explicit switch must not depend on a suspended refresh for the old
    /// shop. Keep the current resolution closed and require fresh membership.
    /// A tap has no authority of its own to grant access to the new shop.
    @discardableResult
    func selectShopFromPicker(_ shopID: UUID, ownerUserID: UUID?,
                              ownerIsCurrent: @escaping @MainActor (UUID) -> Bool) -> Task<Void, Never>? {
        guard let ownerUserID, ownerIsCurrent(ownerUserID),
              let hash = context.accountHash, AccountBindingStore.accountHash(for: ownerUserID) == hash,
              context.linkedShops.contains(where: { $0.shopID == shopID && $0.isValidSelection }) else { return nil }
        guard resolvingMembership else {
            selectShop(shopID)
            return nil
        }
        guard requestedShopID != shopID else { return nil }
        // Retire the old reply synchronously, including the interval before
        // the picker task reaches its first instruction on the main actor.
        refreshGeneration &+= 1
        requestedShopID = shopID
        let generation = refreshGeneration
        let stamp = selectedStore.readSelectionStamp(accountHash: hash)
        let revision = selectedStore.localAuthorizationRevision
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled, ownerIsCurrent(ownerUserID) else { return false }
            return self.context.accountHash == hash
                && self.selectedStore.readSelectionStamp(accountHash: hash) == stamp
                && self.selectedStore.localAuthorizationRevision == revision
        }
        return Task { @MainActor [weak self] in
            guard let self, self.refreshGeneration == generation, self.resolvingMembership,
                  self.requestedShopID == shopID else { return }
            guard isCurrent() else {
                self.resolvingMembership = false
                self.requestedShopID = nil
                self.context = .blocked(accountHash: hash, message: nil)
                return
            }
            await self.refresh(ownerUserID: ownerUserID, retryAdmission: nil,
                               pickerShop: shopID, pickerIsCurrent: isCurrent)
        }
    }

    func selectShop(_ shopID: UUID, ownerUserID: UUID?) {
        guard let ownerUserID, AccountBindingStore.accountHash(for: ownerUserID) == context.accountHash else { return }
        selectShop(shopID)
    }

    func selectShop(_ shopID: UUID) {
        guard let accountHash = context.accountHash,
              let linkedShop = context.linkedShops.first(where: { $0.shopID == shopID && $0.isValidSelection }) else {
            return
        }
        if resolvingMembership {
            requestedShopID = shopID
            return
        }
        let selected = SelectedShop(linkedShop: linkedShop, selectedAt: now())
        guard selectedStore.save(selected, accountHash: accountHash) else { return }
        transientDiscoveryRetry = nil
        refreshGeneration &+= 1
        context = ShopContext(accountHash: accountHash, linkedShops: context.linkedShops, selectedShop: selected)
    }
}
