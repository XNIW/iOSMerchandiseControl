import Foundation
import Supabase

struct CatalogRemoteSupabaseAdapter: SyncAutomaticCatalogRemoteWriting {
    let remote: SupabaseTransportClient
    private let conditionalScope: @Sendable () throws -> Task126VerifiedOwnerStoreScope

    nonisolated init(remote: SupabaseTransportClient,
         conditionalScope: @escaping @Sendable () throws -> Task126VerifiedOwnerStoreScope = {
             try Task126OwnerStoreGate.requireCurrentAutomaticScope()
         }) {
        self.remote = remote
        self.conditionalScope = conditionalScope
    }

    private var query: SupabaseRemoteQueryExecutor {
        SupabaseRemoteQueryExecutor(transport: remote)
    }

    func createSuppliers(_ payloads: [SyncAutomaticSupplierCreatePayload]) async throws -> [RemoteInventorySupplierRow] {
        let scope = try Task126OwnerStoreGate.requireCurrentAutomaticScope()
        let ownerUserID = try await query.requireOwner()
        guard ownerUserID == scope.ownerUserID,
              payloads.allSatisfy({ $0.ownerUserID == ownerUserID && $0.shopID == scope.shopID }) else {
            throw SupabaseTransportClientError.permissionDeniedOrRLS(statusCode: nil, code: nil, message: "Owner mismatch.")
        }
        let client = await query.client()
        do {
            return try await client
                .from("inventory_suppliers")
                .upsert(payloads, onConflict: "id")
                .select(Self.supplierColumns)
                .execute()
                .value
        } catch {
            throw await mappedCreateError(error)
        }
    }

    func updateSupplier(id: UUID, payload: SyncAutomaticSupplierUpdatePayload) async throws -> RemoteInventorySupplierRow {
        _ = try Task126OwnerStoreGate.requireCurrentAutomaticScope()
        let row: RemoteInventorySupplierRow = try await query.updateRow(
            payload,
            table: "inventory_suppliers",
            columns: Self.supplierColumns,
            id: id,
            preserveCatalogWriteRejection: true
        )
        return row
    }

    func createCategories(_ payloads: [SyncAutomaticCategoryCreatePayload]) async throws -> [RemoteInventoryCategoryRow] {
        let scope = try Task126OwnerStoreGate.requireCurrentAutomaticScope()
        let ownerUserID = try await query.requireOwner()
        guard ownerUserID == scope.ownerUserID,
              payloads.allSatisfy({ $0.ownerUserID == ownerUserID && $0.shopID == scope.shopID }) else {
            throw SupabaseTransportClientError.permissionDeniedOrRLS(statusCode: nil, code: nil, message: "Owner mismatch.")
        }
        let client = await query.client()
        do {
            return try await client
                .from("inventory_categories")
                .upsert(payloads, onConflict: "id")
                .select(Self.categoryColumns)
                .execute()
                .value
        } catch {
            throw await mappedCreateError(error)
        }
    }

    func updateCategory(id: UUID, payload: SyncAutomaticCategoryUpdatePayload) async throws -> RemoteInventoryCategoryRow {
        _ = try Task126OwnerStoreGate.requireCurrentAutomaticScope()
        let row: RemoteInventoryCategoryRow = try await query.updateRow(
            payload,
            table: "inventory_categories",
            columns: Self.categoryColumns,
            id: id,
            preserveCatalogWriteRejection: true
        )
        return row
    }

    func createProducts(_ payloads: [SyncAutomaticProductCreatePayload]) async throws -> [RemoteInventoryProductRow] {
        let scope = try conditionalScope()
        let ownerUserID = try await query.requireOwner()
        guard ownerUserID == scope.ownerUserID,
              payloads.allSatisfy({ $0.ownerUserID == ownerUserID && $0.shopID == scope.shopID }) else {
            throw SupabaseTransportClientError.permissionDeniedOrRLS(statusCode: nil, code: nil, message: "Owner mismatch.")
        }
        let client = await query.client()
        guard try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
        do {
            return try await client
                .from("inventory_products")
                .upsert(payloads, onConflict: "id", ignoreDuplicates: true)
                .select(Self.productColumns)
                .execute()
                .value
        } catch {
            throw await mappedCreateError(error)
        }
    }

    func updateProduct(id: UUID, payload: SyncAutomaticProductUpdatePayload) async throws -> RemoteInventoryProductRow {
        throw SupabaseTransportClientError.schemaDrift(message: "Product writes require a version.")
    }

    func archiveProductConditionally(id: UUID, deletedAt: String, expectedVersion: SyncCatalogConditionalVersion)
        async throws -> [RemoteInventoryProductRow] {
        let scope = try conditionalScope()
        guard expectedVersion.expectedDeletedAt == nil, SyncCatalogConditionalVersion.isValidTimestamp(deletedAt) else {
            throw SupabaseTransportClientError.schemaDrift(message: "Invalid product archive.")
        }
        let rows = try await query.updateProductConditionally(
            ["deleted_at": deletedAt], columns: Self.productColumns, id: id,
            ownerUserID: scope.ownerUserID, shopID: scope.shopID,
            expectedVersion: expectedVersion, archiving: true, beforeDispatch: {
                guard try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
            })
        guard try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
        return rows
    }

    func updateProductConditionally(
        id: UUID, payload: SyncAutomaticProductUpdatePayload,
        expectedVersion: SyncCatalogConditionalVersion, changedFields: [String]
    ) async throws -> [RemoteInventoryProductRow] {
        let scope = try conditionalScope()
        let wire = try SyncCatalogConditionalProductWirePayload(payload: payload, changedFields: changedFields)
        let rows = try await query.updateProductConditionally(
            wire, columns: Self.productColumns, id: id, ownerUserID: scope.ownerUserID,
            shopID: scope.shopID, expectedVersion: expectedVersion, beforeDispatch: {
                guard try conditionalScope() == scope else {
                    throw Task126OwnerStoreGateError.scopeChanged
                }
            })
        guard try conditionalScope() == scope else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        return rows
    }

    private func mappedCreateError(_ error: Error) async -> Error {
        if let error = error as? DecodingError {
            return await remote.mapDecodingError(error)
        }
        if let error = error as? PostgrestError {
            if let rejection = SyncCatalogWriteRejectedWithoutCommit.classify(error.code) { return rejection }
            return await remote.mapPostgrestError(error)
        }
        if let error = error as? URLError {
            return await remote.networkError(error)
        }
        return SupabaseTransportClientError.unknown(message: String(describing: error))
    }
}

extension CatalogRemoteSupabaseAdapter: SyncVersionedCatalogRemote {
    func fetchCatalogByIDs(
        supplierIDs: Set<UUID>,
        categoryIDs: Set<UUID>,
        productIDs: Set<UUID>
    ) async throws -> (
        suppliers: [RemoteInventorySupplierRow],
        categories: [RemoteInventoryCategoryRow],
        products: [RemoteInventoryProductRow]
    ) {
        _ = try Task126OwnerStoreGate.requireCurrentAutomaticScope()
        async let suppliers = query.fetchRowsByIDs(
            table: "inventory_suppliers",
            columns: Self.supplierColumns,
            ids: supplierIDs
        ) as [RemoteInventorySupplierRow]
        async let categories = query.fetchRowsByIDs(
            table: "inventory_categories",
            columns: Self.categoryColumns,
            ids: categoryIDs
        ) as [RemoteInventoryCategoryRow]
        async let products = query.fetchRowsByIDs(
            table: "inventory_products",
            columns: Self.productColumns,
            ids: productIDs
        ) as [RemoteInventoryProductRow]
        return try await (suppliers, categories, products)
    }
}

extension CatalogRemoteSupabaseAdapter: SupabaseInventoryLookupByIDFetching {
    func fetchSuppliersByIDs(_ ids: Set<UUID>) async throws -> [RemoteInventorySupplierRow] {
        try await query.fetchRowsByIDs(
            table: "inventory_suppliers",
            columns: Self.supplierColumns,
            ids: ids,
            allowLegacyNullShopRows: true
        )
    }

    func fetchCategoriesByIDs(_ ids: Set<UUID>) async throws -> [RemoteInventoryCategoryRow] {
        try await query.fetchRowsByIDs(
            table: "inventory_categories",
            columns: Self.categoryColumns,
            ids: ids,
            allowLegacyNullShopRows: true
        )
    }
}

extension CatalogRemoteSupabaseAdapter {
    static let supplierColumns = "id,owner_user_id,shop_id,name,updated_at,deleted_at"
    static let categoryColumns = "id,owner_user_id,shop_id,name,updated_at,deleted_at"
    static let productColumns = "id,owner_user_id,shop_id,barcode,item_number,product_name,second_product_name,purchase_price,retail_price,supplier_id,category_id,stock_quantity,updated_at,deleted_at,primary_image_version_id,primary_image_updated_at"

    func fetchProducts(limit: Int = 100) async throws -> [RemoteInventoryProductRow] {
        try await query.fetchRows(
            table: "inventory_products",
            columns: Self.productColumns,
            limit: limit
        )
    }

    func fetchProductsPage(from: Int, to: Int) async throws -> [RemoteInventoryProductRow] {
        let rows: [RemoteInventoryProductRow] = try await query.fetchRowsPage(
            table: "inventory_products",
            columns: Self.productColumns,
            from: from,
            to: to
        )
        return try Task126AutomaticRemoteRowValidator.validate(
            rows,
            ownerUserID: \.ownerUserID,
            shopID: \.shopID
        )
    }

    func fetchDeletedProductIDs(pageSize: Int = 1_000) async throws -> Set<UUID> {
        let limit = max(1, min(pageSize, 1_000))
        var offset = 0
        var deletedProductIDs = Set<UUID>()

        while true {
            try Task.checkCancellation()
            let page = try await fetchProductsPage(from: offset, to: offset + limit - 1)
            for product in page where SupabasePullPreviewNormalizer.semanticString(product.deletedAt) != nil {
                deletedProductIDs.insert(product.id)
            }
            guard page.count == limit else { break }
            offset += limit
        }

        return deletedProductIDs
    }

    func fetchSuppliers(limit: Int = 100) async throws -> [RemoteInventorySupplierRow] {
        try await query.fetchRows(table: "inventory_suppliers", columns: Self.supplierColumns, limit: limit)
    }

    func fetchSuppliersPage(from: Int, to: Int) async throws -> [RemoteInventorySupplierRow] {
        try await query.fetchRowsPage(
            table: "inventory_suppliers",
            columns: Self.supplierColumns,
            from: from,
            to: to
        )
    }

    func fetchCategories(limit: Int = 100) async throws -> [RemoteInventoryCategoryRow] {
        try await query.fetchRows(table: "inventory_categories", columns: Self.categoryColumns, limit: limit)
    }

    func fetchCategoriesPage(from: Int, to: Int) async throws -> [RemoteInventoryCategoryRow] {
        try await query.fetchRowsPage(
            table: "inventory_categories",
            columns: Self.categoryColumns,
            from: from,
            to: to
        )
    }
}

/// The id and proposed instant travel in the immutable catalog envelope. A
/// response for another device, scope, version or patch cannot spend that seal.
nonisolated struct CatalogProductOperation: Codable, Equatable, Sendable {
    let id: UUID
    let device: String
    let effectiveAt: String

    init(changeID: String, device: String, date: Date) throws {
        guard let id = UUID(uuidString: changeID), !device.isEmpty else {
            throw SupabaseTransportClientError.schemaDrift(message: "Invalid product operation.")
        }
        self.id = id
        self.device = device
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        effectiveAt = formatter.string(from: date)
    }
}

protocol ReceiptedCatalogRemote: SyncVersionedCatalogRemote {
    func applyProduct(id: UUID, operation: CatalogProductOperation,
                      payload: SyncAutomaticProductUpdatePayload, expectedVersion: SyncCatalogConditionalVersion,
                      changedFields: [String]) async throws -> RemoteInventoryProductRow
}

nonisolated struct CatalogProductRequest: Encodable, Sendable {
    let p_operation: UUID
    let p_owner: UUID
    let p_shop: UUID
    let p_product: UUID
    let p_device: String
    let p_expected: String
    let p_effective: String
    let p_patch: SyncCatalogConditionalProductWirePayload

    // NSDictionary considers true equal to 1. A boolean in the returned
    // patch must never confirm (or retire) a numeric business operation.
    private enum Field: Decodable, Equatable {
        case null, string(Data), number(Decimal)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() { self = .null }
            else if let text = try? value.decode(String.self) { self = .string(Data(text.utf8)) }
            else {
                guard (try? value.decode(Bool.self)) == nil else { throw CatalogProductRequest.invalid }
                self = .number(try value.decode(Decimal.self))
            }
        }
    }

    private struct Receipt: Decodable {
        let operation_id: UUID
        let owner_user_id: UUID
        let shop_id: UUID
        let product_id: UUID
        let device_id: String
        let expected_at: String
        let effective_at: String
        let status: String
        let patch: [String: Field]
        let product: RemoteInventoryProductRow?
    }

    // Compare the exact six-digit instant. Foundation's fractional Date
    // parsing alone is insufficient to guard a PostgreSQL row version.
    private static func instant(_ raw: String) throws -> Int64 {
        guard SyncCatalogConditionalVersion.isValidTimestamp(raw) else { throw invalid }
        let seconds = String(raw.prefix(19))
        let suffix = raw.dropFirst(19)
        let fraction = suffix.drop(while: { $0 == "." }).prefix(while: { $0.isNumber })
        let zone = suffix.suffix(raw.hasSuffix("Z") ? 1 : 6)
        guard let base = ISO8601DateFormatter().date(from: seconds + zone),
              let micros = Int64(fraction + String(repeating: "0", count: 6 - fraction.count)) else {
            throw invalid
        }
        return Int64(base.timeIntervalSince1970) * 1_000_000 + micros
    }

    private static var invalid: SupabaseTransportClientError {
        .schemaDrift(message: "Unconfirmed catalog receipt.")
    }

    func validated(_ data: Data) throws -> RemoteInventoryProductRow {
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.operation_id == p_operation, receipt.owner_user_id == p_owner,
              receipt.shop_id == p_shop, receipt.product_id == p_product, receipt.device_id == p_device,
              try Self.instant(receipt.expected_at) == Self.instant(p_expected),
              try Self.instant(receipt.effective_at) == Self.instant(p_effective),
              receipt.patch == (try JSONDecoder().decode([String: Field].self, from: JSONEncoder().encode(p_patch)))
        else { throw Self.invalid }
        if receipt.status == "stale", receipt.product == nil {
            throw SyncCatalogWriteRejectedWithoutCommit(sqlstate: "catalog_receipt_stale_v1")
        }
        guard receipt.status == "applied", let row = receipt.product,
              row.id == p_product, row.ownerUserID == p_owner, row.shopID == p_shop, row.deletedAt == nil,
              try Self.instant(row.updatedAt) >= Self.instant(p_expected) else { throw Self.invalid }
        return row
    }
}

extension CatalogRemoteSupabaseAdapter: ReceiptedCatalogRemote {
    func applyProduct(id: UUID, operation: CatalogProductOperation,
                      payload: SyncAutomaticProductUpdatePayload, expectedVersion: SyncCatalogConditionalVersion,
                      changedFields: [String]) async throws -> RemoteInventoryProductRow {
        let scope = try conditionalScope()
        try expectedVersion.validate()
        guard operation.device == scope.deviceInstallID, expectedVersion.expectedDeletedAt == nil,
              try await query.requireOwner() == scope.ownerUserID else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        let request = CatalogProductRequest(p_operation: operation.id,
            p_owner: scope.ownerUserID, p_shop: scope.shopID, p_product: id,
            p_device: operation.device, p_expected: expectedVersion.expectedUpdatedAt, p_effective: operation.effectiveAt,
            p_patch: try SyncCatalogConditionalProductWirePayload(payload: payload, changedFields: changedFields))
        let client = await query.client()
        guard try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
        let available: Bool = try await client.rpc("mobile_catalog_product_contract_v1",
            params: ["p_shop": scope.shopID.uuidString, "p_device": operation.device]).execute().value
        guard available, try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
        let data = try await client.rpc("mobile_catalog_apply_product_v1", params: request).execute().data
        guard try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
        return try request.validated(data)
    }
}

// Read-only view of accepted changes which could not occupy another legacy
// second. This feed is never forwarded to the write outbox or recovery digest.
nonisolated struct AdditionalCatalogPrice: Codable, Sendable {
    let ordinal: Int64
    let operation_id: UUID
    let id: UUID
    let shop_id: UUID
    let product_id: UUID
    let type: String
    let price: Double
    let effective_at: String
    let accepted_at: String
    let projected: Bool
}

nonisolated struct AdditionalCatalogHistory {
    let shop: UUID
    let product: UUID
    private(set) var rows: [AdditionalCatalogPrice] = []
    private var ids = Set<UUID>()
    private var operations = Set<String>()
    static let pageSize = 100
    var cursor: Int64? { rows.last?.ordinal }

    init(shop: UUID, product: UUID) {
        self.shop = shop
        self.product = product
    }

    mutating func append(_ page: [AdditionalCatalogPrice]) throws {
        guard page.count <= Self.pageSize else { throw CatalogConflictResolutionError.invalidReceipt }
        for row in page {
            guard !row.projected, row.shop_id == shop, row.product_id == product,
                  row.ordinal > 0, cursor.map({ row.ordinal < $0 }) ?? true,
                  row.type == "PURCHASE" || row.type == "RETAIL",
                  row.price.isFinite, row.price >= 0,
                  SupabaseRemoteDateParser.parse(row.effective_at) != nil,
                  SupabaseRemoteDateParser.parse(row.accepted_at) != nil,
                  ids.insert(row.id).inserted, operations.insert(row.operation_id.uuidString + row.type).inserted else {
                throw CatalogConflictResolutionError.invalidReceipt
            }
            rows.append(row)
        }
    }

    private static let byteLimit = 2_000_000

    mutating func restore(_ url: URL) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= Self.byteLimit else { return }
        let cached = try JSONDecoder().decode([AdditionalCatalogPrice].self, from: Data(contentsOf: url))
        for index in stride(from: 0, to: cached.count, by: Self.pageSize) {
            try append(Array(cached[index...].prefix(Self.pageSize)))
        }
    }

    func store(_ url: URL) throws {
        guard !rows.isEmpty else { return }
        let data = try JSONEncoder().encode(rows)
        if data.count <= Self.byteLimit {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        }
    }
}

extension CatalogRemoteSupabaseAdapter {
    private nonisolated struct ExtraPage: Encodable, Sendable {
        let p_shop: UUID
        let p_product: UUID
        let p_device: String
        let p_before: Int64?
        let p_only_extra = true
    }

    func additionalPrices(product: UUID, before: Int64?) async throws -> [AdditionalCatalogPrice] {
        let scope = try conditionalScope()
        let client = await query.client()
        guard try await query.requireOwner() == scope.ownerUserID, try conditionalScope() == scope else {
            throw Task126OwnerStoreGateError.scopeChanged
        }
        let params = ExtraPage(p_shop: scope.shopID, p_product: product,
            p_device: scope.deviceInstallID, p_before: before)
        let rows: [AdditionalCatalogPrice] = try await client.rpc("mobile_catalog_applied_prices_v1",
            params: params).execute().value
        guard try conditionalScope() == scope else { throw Task126OwnerStoreGateError.scopeChanged }
        return rows
    }
}
